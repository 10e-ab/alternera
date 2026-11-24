defmodule AlterneraProxy.Plugins.ApiDocs.Editor do
  @moduledoc """
  Editor for a Serve API docs step's settings
  (`AlterneraProxy.Plugins.ApiDocs`), mounted by the pipeline editor once
  per step:

    * **API definitions** (`api_definitions`): *All* (none stored, every
      definition of the tenant, one added later included) or *Some*, the
      ones ticked from the tenant's definitions (`api_definitions`,
      `AlterneraProxy.Plugin.Editor`). The last ticked one cannot be
      unticked: an empty list would read as every definition. A stored name no definition has any
      more stays listed, ticked, and says so.
    * **Version** (`api_definitions_version`): empty for each one's newest
      release, a version range, or `draft`; a warning under `draft`,
      which a pipeline release refuses while the tenant requires released
      API definitions.
    * **Try it out** (`try_it_out`, stored only as `false`) and **Title**
      (`title`).

  The settings go to the pipeline editor with
  `Plugin.Editor.notify_step_settings_changed/2`.
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  @keys ~w(api_definitions api_definitions_version try_it_out title)

  @version_suggestions [
    %{value: "*", description: "Each definition's newest release (as when empty)"},
    %{value: "^1", description: "The highest 1.x release of each definition"},
    %{value: "draft", description: "The stored definitions, unreleased"}
  ]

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
      "ApiDocsEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("scope", %{"scope" => "all"}, socket) do
    put_settings(socket, Map.delete(settings(socket.assigns.settings), "api_definitions"))
  end

  def handle_event("scope", %{"scope" => "some"}, socket) do
    settings = settings(socket.assigns.settings)

    case Map.get(settings, "api_definitions") do
      [_ | _] ->
        {:noreply, socket}

      _all ->
        # Some, with every definition ticked to start from.
        names = Enum.map(socket.assigns.api_definitions, & &1.name)
        put_settings(socket, put_names(settings, names))
    end
  end

  def handle_event("toggle", %{"name" => name}, socket) when is_binary(name) do
    settings = settings(socket.assigns.settings)
    names = List.wrap(Map.get(settings, "api_definitions"))

    cond do
      # The last one stays ticked: none listed would mean every definition.
      names == [name] ->
        {:noreply, socket}

      name in names ->
        put_settings(socket, put_names(settings, List.delete(names, name)))

      true ->
        put_settings(socket, put_names(settings, names ++ [name]))
    end
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    settings = settings(socket.assigns.settings)

    case {String.replace_prefix(name, socket.assigns.prefix <> "-", ""), Map.fetch!(params, name)} do
      {"version", version} when is_binary(version) ->
        put_settings(socket, put_text(settings, "api_definitions_version", version))

      {"title", title} when is_binary(title) ->
        put_settings(socket, put_text(settings, "title", title))

      {"try-it-out", value} ->
        settings =
          if value == "true",
            do: Map.delete(settings, "try_it_out"),
            else: Map.put(settings, "try_it_out", false)

        put_settings(socket, settings)

      {field, value} ->
        Logger.warning("ApiDocsEditor ignored a change of #{field} to #{inspect(value)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ApiDocsEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp put_names(settings, names), do: Map.put(settings, "api_definitions", names)

  # The pipeline editor hears of a change only when the settings changed.
  defp put_settings(socket, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  # Only the keys the plugin reads, string keys; `try_it_out` only as false.
  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(@keys)
    |> then(&if(&1["try_it_out"] == true, do: Map.delete(&1, "try_it_out"), else: &1))
    |> then(&if(&1["api_definitions"] == [], do: Map.delete(&1, "api_definitions"), else: &1))
  end

  defp settings(_settings), do: %{}

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)
    picked = List.wrap(Map.get(settings, "api_definitions"))
    known = Enum.map(assigns.api_definitions, & &1.name)
    version = settings["api_definitions_version"]

    assigns =
      assign(assigns,
        all: picked == [],
        picked: picked,
        rows:
          Enum.map(assigns.api_definitions, &{&1.name, &1}) ++
            for(name <- picked, name not in known, do: {name, nil}),
        version: version,
        draft: is_binary(version) and String.trim(version) == "draft",
        try_it_out: Map.get(settings, "try_it_out", true),
        title: settings["title"],
        version_suggestions: @version_suggestions
      )

    ~H"""
    <div id={@id} data-step-editor="api_docs" class="group/code">
      <.section_toggle id={@id}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Answers the request with a page that shows API definitions as browsable docs, with their examples, instead of contacting the upstream. On a path under a definition's base path, on one of its hosts, the page shows that definition; anywhere else it shows them all with a picker. Give the pipeline a path such as /docs, matched with "starts with" or "equals without query" so that the page's own files reach it too.
        </p>

        <div>
          <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">
            API definitions
          </span>
          <div
            id={"#{@prefix}-scope"}
            class="alternera-segmented mt-1"
            role="radiogroup"
            aria-label="Which API definitions"
          >
            <button
              type="button"
              id={"#{@prefix}-scope-all"}
              role="radio"
              aria-checked={to_string(@all)}
              class="alternera-segment px-3"
              phx-click="scope"
              phx-value-scope="all"
              phx-target={@myself}
              disabled={@read_only}
            >
              All
            </button>
            <button
              type="button"
              id={"#{@prefix}-scope-some"}
              role="radio"
              aria-checked={to_string(not @all)}
              class="alternera-segment px-3"
              phx-click="scope"
              phx-value-scope="some"
              phx-target={@myself}
              disabled={@read_only or @api_definitions == []}
            >
              Some
            </button>
          </div>
          <p
            :if={@all}
            id={"#{@prefix}-scope-all-note"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            Every API definition of the tenant, one added later included.
          </p>
          <ul :if={not @all} id={"#{@prefix}-definitions"} class="mt-1 space-y-1">
            <li :for={{name, definition} <- @rows} class="flex items-center gap-2 text-sm">
              <input
                type="checkbox"
                id={"#{@prefix}-definition-#{Base.url_encode64(name, padding: false)}"}
                class="alternera-check"
                checked={name in @picked}
                phx-click="toggle"
                phx-value-name={name}
                phx-target={@myself}
                disabled={@read_only or @picked == [name]}
                title={
                  if @picked == [name], do: "At least one stays ticked; pick All for every definition"
                }
              />
              <label
                for={"#{@prefix}-definition-#{Base.url_encode64(name, padding: false)}"}
                class="text-gray-800 dark:text-gray-200"
              >
                {name}
              </label>
              <span
                :if={definition && definition.base_path}
                class="font-mono text-xs text-gray-500 dark:text-gray-300"
              >
                {definition.base_path}
              </span>
              <span :if={is_nil(definition)} class="text-xs text-red-600 dark:text-red-400">
                not found; save refuses the step: tick another and untick this one, or pick All
              </span>
            </li>
          </ul>
          <p
            :if={@api_definitions == []}
            id={"#{@prefix}-definitions-none"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            The tenant has no API definitions yet: import or generate one on the APIs tab.
          </p>
        </div>

        <div>
          <label
            for={"#{@prefix}-version"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Version
          </label>
          <.suggest_input
            id={"#{@prefix}-version"}
            name={"#{@prefix}-version"}
            value={@version}
            suggestions={@version_suggestions}
            placeholder="newest release"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class="alternera-input-sm w-48 font-mono"
            wrapper_class="mt-1"
          />
          <p id={"#{@prefix}-version-note"} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Empty shows each definition's newest release and leaves out one with none; a range such as ^1 the highest release it matches; draft the definitions as they are stored.
          </p>
          <p
            :if={@draft}
            id={"#{@prefix}-version-draft"}
            class="mt-1 text-xs text-amber-700 dark:text-amber-400"
          >
            The docs show unreleased drafts. A pipeline release refuses this while the tenant requires released API definitions.
          </p>
        </div>

        <div class="flex items-center gap-2">
          <form
            id={"#{@prefix}-form"}
            phx-change="change"
            phx-target={@myself}
            class="flex items-center gap-2"
          >
            <input type="hidden" name={"#{@prefix}-try-it-out"} value="false" />
            <input
              type="checkbox"
              id={"#{@prefix}-try-it-out"}
              name={"#{@prefix}-try-it-out"}
              value="true"
              class="alternera-check"
              checked={@try_it_out}
              disabled={@read_only}
            />
            <label for={"#{@prefix}-try-it-out"} class="text-sm text-gray-800 dark:text-gray-200">
              Try it out: readers may send requests to the API from the page
            </label>
          </form>
        </div>

        <div>
          <label
            for={"#{@prefix}-title"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Title
          </label>
          <input
            type="text"
            id={"#{@prefix}-title"}
            name={"#{@prefix}-title"}
            value={@title}
            placeholder="API docs"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class="alternera-input-sm mt-1 w-full"
          />
        </div>
      </div>
    </div>
    """
  end
end
