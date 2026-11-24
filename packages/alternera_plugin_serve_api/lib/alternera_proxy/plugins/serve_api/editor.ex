defmodule AlterneraProxy.Plugins.ServeApi.Editor do
  @moduledoc """
  Editor for a Serve API definition step's settings
  (`AlterneraProxy.Plugins.ServeApi`), mounted by the pipeline editor
  once per step:

    * **API definition** (`api_definition`), picked from the tenant's
      definitions (`api_definitions`, `AlterneraProxy.Plugin.Editor`), with
      its base path and how many operations it has, and which version the
      step serves: the draft while you develop, the Active version
      (`active_version`) in a release, or, for a definition with no Active
      version, that one is needed before a pipeline release (with a link
      to the definition where the page can open it). A stored name no
      definition has any more stays picked and says so.
    * **Own version (rare)** (`api_definition_version`), an override left
      empty as a rule: a version range of the picked definition's releases
      (`^1.4`, `~1.4.2`, `1.x`, `1.4.0`) or `draft`, suggested from its
      released versions (`versions`, highest first,
      `Plugin.Editor.DefinitionVersion.suggestions/1`). Picking a
      definition sets no version. Under it the newest releases, and a
      warning while it holds `draft`, which a pipeline release refuses.
    * **Format**, JSON or YAML (`format`, stored only as `"yaml"`).

  The settings go to the pipeline editor with
  `Plugin.Editor.notify_step_settings_changed/2`.
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.DefinitionVersion

  @select_class "alternera-input-sm"

  # How many released versions the line under Own version names.
  @shown_versions 5
  @formats [{"JSON (application/json)", "json"}, {"YAML (application/yaml)", "yaml"}]

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:api_definitions, fn -> [] end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ServeApiEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    settings = settings(socket.assigns.settings)

    case {String.replace_prefix(name, socket.assigns.prefix <> "-", ""), Map.fetch!(params, name)} do
      {"api-definition", ""} ->
        put_settings(socket, Map.delete(settings, "api_definition"))

      {"api-definition", definition} when is_binary(definition) ->
        put_settings(socket, Map.put(settings, "api_definition", definition))

      {"api-definition-version", version} when is_binary(version) ->
        put_settings(socket, put_text(settings, "api_definition_version", version))

      {"format", "yaml"} ->
        put_settings(socket, Map.put(settings, "format", "yaml"))

      {"format", "json"} ->
        put_settings(socket, Map.delete(settings, "format"))

      {field, value} ->
        Logger.warning("ServeApiEditor ignored a change of #{field} to #{inspect(value)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ServeApiEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # The pipeline editor hears of a change only when the settings changed.
  defp put_settings(socket, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  defp picked(definitions, name), do: Enum.find(definitions, &(&1.name == name))

  # The step's own version, trimmed, or nil when it follows the API's
  # Active version (none given).
  defp own_version(version) when is_binary(version) do
    case String.trim(version) do
      "" -> nil
      version -> if String.downcase(version) == "draft", do: "draft", else: version
    end
  end

  defp own_version(_version), do: nil

  defp versions(definition), do: DefinitionVersion.versions(definition)

  # Only the keys the plugin reads, string keys; `format` only as `yaml`.
  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(["api_definition", "api_definition_version", "format"])
    |> then(&if(&1["format"] == "json", do: Map.delete(&1, "format"), else: &1))
  end

  defp settings(_settings), do: %{}

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)
    name = settings["api_definition"]
    picked = picked(assigns.api_definitions, name)
    versions = versions(picked)
    version = settings["api_definition_version"]

    assigns =
      assign(assigns,
        name: name,
        picked: picked,
        version: version,
        own_version: own_version(version),
        versions: versions,
        shown_versions: Enum.take(versions, @shown_versions),
        more_versions: max(length(versions) - @shown_versions, 0),
        version_suggestions: DefinitionVersion.suggestions(versions),
        names: Enum.map(assigns.api_definitions, & &1.name),
        format: Map.get(settings, "format", "json"),
        formats: @formats,
        select_class: @select_class
      )

    ~H"""
    <div id={@id} data-step-editor="serve_api" class="group/code">
      <.section_toggle id={@id}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Answers the request with an API definition's whole OpenAPI document, the schemas it refers to included, instead of contacting the upstream. Give the pipeline a path such as /openapi.json; its sign-in and release control apply as to any other pipeline.
        </p>

        <div>
          <label
            for={"#{@prefix}-api-definition"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            API definition
          </label>
          <select
            id={"#{@prefix}-api-definition"}
            name={"#{@prefix}-api-definition"}
            phx-change="change"
            phx-target={@myself}
            disabled={@read_only}
            class={[@select_class, "mt-1 w-full"]}
          >
            <option value="" selected={is_nil(@name)}>Pick an API definition</option>
            <option :if={@name && is_nil(@picked)} value={@name} selected>
              {@name} (not found)
            </option>
            <option :for={name <- @names} value={name} selected={name == @name}>{name}</option>
          </select>
          <p
            :if={@picked}
            id={"#{@prefix}-api-definition-info"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            <span :if={@picked.base_path}>
              Base path <span class="font-mono">{@picked.base_path}</span> ·
            </span>
            {length(@picked.operations)} {if length(@picked.operations) == 1,
              do: "operation",
              else: "operations"}
          </p>
          <p
            :if={@picked && is_nil(@own_version)}
            id={"#{@prefix}-api-definition-follows"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            Serves the draft while you develop.
            <%= if @picked[:active_version] do %>
              A release uses the Active version, <span class="font-mono">{@picked.active_version}</span>.
            <% else %>
              This API has no Active version yet: release it and make a version active before a pipeline release.
              <a
                :if={@picked[:href]}
                id={"#{@prefix}-api-definition-versions-open"}
                href={@picked.href}
                data-workbench-open={@picked[:open_key]}
                class="text-blue-600 hover:underline dark:text-blue-400"
              >Open {@picked.name}</a>
            <% end %>
          </p>
          <p
            :if={@picked && @own_version}
            id={"#{@prefix}-api-definition-follows"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            The step's own version, <span class="font-mono">{@own_version}</span>, replaces the API's Active version
            <%= if @picked[:active_version] do %>
              (<span class="font-mono">{@picked.active_version}</span>).
            <% else %>
              (it has none yet).
            <% end %>
          </p>
          <p
            :if={@name && is_nil(@picked) && @api_definitions != []}
            id={"#{@prefix}-api-definition-missing"}
            class="mt-1 text-xs text-red-600 dark:text-red-400"
          >
            There is no API definition named {@name}; save refuses the step until one is picked.
          </p>
          <p
            :if={@api_definitions == [] && is_nil(@name)}
            id={"#{@prefix}-api-definition-none"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            The tenant has no API definitions yet: import or generate one on the APIs tab.
          </p>
        </div>

        <div :if={@name}>
          <label
            for={"#{@prefix}-api-definition-version"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Own version (rare)
          </label>
          <.suggest_input
            id={"#{@prefix}-api-definition-version"}
            name={"#{@prefix}-api-definition-version"}
            value={@version}
            suggestions={@version_suggestions}
            placeholder="Active version"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class="alternera-input-sm w-48 font-mono"
            wrapper_class="mt-1"
          />
          <p
            id={"#{@prefix}-api-definition-version-help"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            Leave empty to follow the API's Active version. A range picks a release; draft reads the stored definition and a pipeline release refuses it.
          </p>
          <p
            :if={@versions != []}
            id={"#{@prefix}-api-definition-versions"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            Releases: <span class="font-mono">{Enum.join(@shown_versions, ", ")}</span>
            <span :if={@more_versions > 0}>and {@more_versions} older</span>
          </p>
          <p
            :if={@own_version == "draft"}
            id={"#{@prefix}-api-definition-version-draft"}
            class="mt-1 text-xs text-amber-700 dark:text-amber-400"
          >
            The step reads the draft for live traffic too, and a pipeline release refuses it. Leave the field empty to follow the Active version.
          </p>
        </div>

        <div>
          <label
            for={"#{@prefix}-format"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Format
          </label>
          <select
            id={"#{@prefix}-format"}
            name={"#{@prefix}-format"}
            phx-change="change"
            phx-target={@myself}
            disabled={@read_only}
            class={@select_class}
          >
            {Phoenix.HTML.Form.options_for_select(@formats, @format)}
          </select>
        </div>
      </div>
    </div>
    """
  end
end
