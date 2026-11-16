defmodule AlterneraProxy.Plugins.ServeApi.Editor do
  @moduledoc """
  Editor for a Serve API definition step's settings
  (`AlterneraProxy.Plugins.ServeApi`), mounted by the pipeline editor
  once per step:

    * **API definition** (`api_definition`), picked from the tenant's
      definitions (`api_definitions`, `AlterneraProxy.Plugin.Editor`), with
      its base path and how many operations it has. A stored name no
      definition has any more stays picked and says so.
    * **Version** (`api_definition_version`), a version range of the picked
      definition's releases (`^1.4`, `~1.4.2`, `1.x`, `1.4.0`) or `draft`,
      suggested from its released versions (`versions`, highest first).
      Picking a definition while the version is empty fills `^` and its
      highest release; one with no releases stays on the draft. Under it
      the releases, and a warning while a definition that has releases is
      served as a draft, which a pipeline release refuses.
    * **Format**, JSON or YAML (`format`, stored only as `"yaml"`).

  The settings go to the pipeline editor with
  `Plugin.Editor.notify_step_settings_changed/2`.
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  @select_class "alternera-input-sm"
  @formats [{"JSON (application/json)", "json"}, {"YAML (application/yaml)", "yaml"}]
  # How many released versions the hint under Version names.
  @shown_versions 5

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
        settings =
          settings
          |> Map.put("api_definition", definition)
          |> default_version(socket.assigns.api_definitions, definition)

        put_settings(socket, settings)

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

  # A definition picked while the version is empty links its highest
  # release; one with no releases (or none known) stays on the draft.
  defp default_version(%{"api_definition_version" => _} = settings, _definitions, _name),
    do: settings

  defp default_version(settings, definitions, name) do
    case versions(picked(definitions, name)) do
      [highest | _] -> Map.put(settings, "api_definition_version", "^" <> highest)
      [] -> settings
    end
  end

  defp picked(definitions, name), do: Enum.find(definitions, &(&1.name == name))

  defp versions(%{versions: versions}) when is_list(versions), do: versions
  defp versions(_definition), do: []

  # The version is a draft link while it is empty or says draft.
  defp draft?(nil), do: true
  defp draft?(version), do: String.downcase(String.trim(version)) in ["", "draft"]

  defp version_suggestions(versions) do
    draft = %{value: "draft", description: "The stored definition, unreleased"}

    caret =
      Enum.map(
        versions,
        &%{value: "^" <> &1, description: "The highest compatible release from #{&1}"}
      )

    exact = Enum.map(versions, &%{value: &1, description: "Release #{&1} only"})

    [draft | caret ++ exact]
  end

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
        versions: versions,
        shown_versions: Enum.take(versions, @shown_versions),
        more_versions: max(length(versions) - @shown_versions, 0),
        draft: draft?(version),
        version_suggestions: version_suggestions(versions),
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
            Version
          </label>
          <.suggest_input
            id={"#{@prefix}-api-definition-version"}
            name={"#{@prefix}-api-definition-version"}
            value={@version}
            suggestions={@version_suggestions}
            placeholder="draft"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class="alternera-input-sm w-48 font-mono"
            wrapper_class="mt-1"
          />
          <p
            :if={@versions != []}
            id={"#{@prefix}-api-definition-versions"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            Releases: <span class="font-mono">{Enum.join(@shown_versions, ", ")}</span>
            <span :if={@more_versions > 0}>and {@more_versions} older</span>
          </p>
          <p
            :if={@picked && @versions == []}
            id={"#{@prefix}-api-definition-versions-none"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            No releases yet: the step serves the draft, and a pipeline release refuses it.
          </p>
          <p
            :if={@versions != [] && @draft}
            id={"#{@prefix}-api-definition-version-draft"}
            class="mt-1 text-xs text-amber-700 dark:text-amber-400"
          >
            The step serves the draft: a pipeline release refuses a step linked to a draft. Pick a release, such as ^{hd(
              @versions
            )}.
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
