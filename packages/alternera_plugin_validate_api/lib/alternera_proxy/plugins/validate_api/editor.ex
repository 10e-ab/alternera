defmodule AlterneraProxy.Plugins.ValidateApi.Editor do
  @moduledoc """
  Editor for a Validate API definition step's settings
  (`AlterneraProxy.Plugins.ValidateApi`), mounted by the pipeline editor
  once per step:

    * **API definition** (`api_definition`), picked from the tenant's
      definitions (`api_definitions`, `AlterneraProxy.Plugin.Editor`), with
      its base path and how many operations it has under it, and which
      version the step checks against: the draft while you develop, the
      Active version (`active_version`) in a release, or, for a definition
      with no Active version, that one is needed before a pipeline release
      (with a link to the definition where the page can open it). A
      stored name no definition has any more stays picked and says so.
    * **Own version (rare)** (`api_definition_version`), an override left
      empty as a rule: a version range of the picked definition's releases
      (`^1.4`, `~1.4.2`, `1.x`, `1.4.0`) or `draft`, suggested from its
      released versions (`versions`, highest first,
      `Plugin.Editor.DefinitionVersion.suggestions/1`). Picking a
      definition sets no version. Under it the newest releases, and a
      warning while it holds `draft`, which a pipeline release refuses.
    * **Check**, a checkbox per part of the message: Path parameters,
      Query parameters, Headers and Body on a request; Status, Headers and
      Body on a response. Each is on unless stored as `false`, and only
      `false` is stored.
    * **On mismatch**, Fail the step or Continue (`on_invalid`, stored only
      as `"continue"`).
    * **To** (`targets`), the `TargetList` of the plugin's outputs (`valid`,
      `errors`), left out of the settings while there are none.

  The settings go to the pipeline editor with
  `Plugin.Editor.notify_step_settings_changed/2`.
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.DefinitionVersion
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugins.ValidateApi

  @row_input_class "w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
  @select_class "alternera-input-sm"

  # How many released versions the line under Own version names.
  @shown_versions 5

  @request_checks [
    {"path", "Path parameters"},
    {"query", "Query parameters"},
    {"headers", "Headers"},
    {"cookies", "Cookies"},
    {"body", "Body"}
  ]
  @response_checks [{"status", "Status"}, {"headers", "Headers"}, {"body", "Body"}]
  @check_keys ~w(path query headers cookies body status)

  @on_invalid [{"Fail the step", "fail"}, {"Continue", "continue"}]

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:json_paths, fn -> %{} end)
     |> assign_new(:name_hints, fn -> %{} end)
     |> assign_new(:api_definitions, fn -> [] end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ValidateApiEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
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

      {"on-invalid", "continue"} ->
        put_settings(socket, Map.put(settings, "on_invalid", "continue"))

      {"on-invalid", "fail"} ->
        put_settings(socket, Map.delete(settings, "on_invalid"))

      {field, value} ->
        Logger.warning("ValidateApiEditor ignored a change of #{field} to #{inspect(value)}")
        {:noreply, socket}
    end
  end

  def handle_event("change", params, socket) do
    Logger.warning("ValidateApiEditor ignored a change of #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # A check box: on is the default and stored as nothing.
  # The new state rides in `turn_on`, not `value`: a click on a checkbox
  # sends the input's own `value` ("on") under that key, over any
  # `phx-value-value`, so a box ticked back on read as turned off.
  def handle_event("check", %{"check" => key} = params, socket) when key in @check_keys do
    settings = settings(socket.assigns.settings)

    settings =
      if params["turn_on"] == "true",
        do: Map.delete(settings, key),
        else: Map.put(settings, key, false)

    put_settings(socket, settings)
  end

  def handle_event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    case TargetList.changed(params, prefix, rows(settings), side(settings), ValidateApi.outputs()) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("ValidateApiEditor ignored a To row change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("add_target", _params, socket) do
    settings = settings(socket.assigns.settings)

    put_settings(
      socket,
      put_rows(settings, TargetList.add(rows(settings), ValidateApi.outputs()))
    )
  end

  def handle_event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("ValidateApiEditor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ValidateApiEditor ignored #{event}: #{inspect(Map.keys(params))}")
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

  defp versions(definition), do: DefinitionVersion.versions(definition)

  # Only the keys the plugin reads, string keys; a check only as `false`,
  # `on_invalid` only as `continue`, `targets` only with rows.
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    settings
    |> Map.take([
      "direction",
      "api_definition",
      "api_definition_version",
      "on_invalid",
      "targets" | @check_keys
    ])
    |> Map.reject(fn {key, value} -> key in @check_keys and value != false end)
    |> then(&if(&1["on_invalid"] == "fail", do: Map.delete(&1, "on_invalid"), else: &1))
    |> put_rows(TargetList.rows(settings, ValidateApi.outputs()))
  end

  defp settings(_settings), do: %{}

  defp rows(settings), do: TargetList.rows(settings, ValidateApi.outputs())

  defp put_rows(settings, []), do: Map.delete(settings, "targets")
  defp put_rows(settings, rows), do: Map.put(settings, "targets", rows)

  defp side(%{"direction" => "response"}), do: "response"
  defp side(%{"direction" => "answer"}), do: "answer"
  defp side(_settings), do: "request"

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

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)
    side = side(settings)
    name = settings["api_definition"]
    picked = picked(assigns.api_definitions, name)
    versions = versions(picked)
    version = settings["api_definition_version"]

    assigns =
      assign(assigns,
        side: side,
        name: name,
        picked: picked,
        version: version,
        own_version: own_version(version),
        versions: versions,
        shown_versions: Enum.take(versions, @shown_versions),
        more_versions: max(length(versions) - @shown_versions, 0),
        version_suggestions: DefinitionVersion.suggestions(versions),
        names: Enum.map(assigns.api_definitions, & &1.name),
        checks: if(side == "response", do: @response_checks, else: @request_checks),
        settings_now: settings,
        on_invalid: Map.get(settings, "on_invalid", "fail"),
        on_invalid_options: @on_invalid,
        rows: rows(settings),
        outputs: ValidateApi.outputs(),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        row_input_class: @row_input_class,
        select_class: @select_class
      )

    ~H"""
    <div id={@id} data-step-editor="validate_api" class="group/code">
      <.section_toggle id={@id}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          <%= if @side == "response" do %>
            Checks the response against the operation the request reached in an API definition: that the definition gives its status, its declared headers and its body. A mismatch fails with type validation and status 502.
            A Configuration step may turn response checks off for the requests it matches (Plugin settings, Validate API definition, Response check set to skip), for example in production: the step then does not run and no response body is held for it.
          <% else %>
            Checks the request against an API definition: the operation its method and path reach under the base path, then that operation's parameters and body. A mismatch fails with type validation and status 400 (404 for a path the definition does not have, 405 for a method it does not have there). To check responses too, add this step in After.
            A Configuration step may turn request checks off for the requests it matches (Plugin settings, Validate API definition, Request check set to skip): the step then does not run, and a request the definition does not have goes on.
          <% end %>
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
            Checks against the draft while you develop.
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

        <fieldset>
          <legend class="block text-xs font-medium text-gray-700 dark:text-gray-300">Check</legend>
          <div class="mt-1 flex flex-wrap gap-x-4 gap-y-1">
            <label
              :for={{key, label} <- @checks}
              for={"#{@prefix}-check-#{key}"}
              class="inline-flex items-center gap-1.5 text-sm text-gray-700 dark:text-gray-200"
            >
              <input
                type="checkbox"
                id={"#{@prefix}-check-#{key}"}
                checked={Map.get(@settings_now, key) != false}
                phx-click="check"
                phx-value-check={key}
                phx-value-turn_on={to_string(Map.get(@settings_now, key) == false)}
                phx-target={@myself}
                disabled={@read_only}
                class="alternera-check"
              />
              {label}
            </label>
          </div>
        </fieldset>

        <div>
          <label
            for={"#{@prefix}-on-invalid"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            On mismatch
          </label>
          <select
            id={"#{@prefix}-on-invalid"}
            name={"#{@prefix}-on-invalid"}
            phx-change="change"
            phx-target={@myself}
            disabled={@read_only}
            class={@select_class}
          >
            {Phoenix.HTML.Form.options_for_select(@on_invalid_options, @on_invalid)}
          </select>
          <p id={"#{@prefix}-on-invalid-help"} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Continue reports a mismatch instead of failing: the step writes Valid (false) and Errors where the To rows say, and the execution shows them. A match writes Valid true and no errors either way.
          </p>
        </div>

        <TargetList.list
          prefix={@prefix}
          rows={@rows}
          outputs={@outputs}
          side={@side}
          errors={@errors}
          hints={@location_hints}
          target={@myself}
          input_class={@row_input_class}
          select_class={@select_class}
        />
      </div>
    </div>
    """
  end
end
