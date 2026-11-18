defmodule AlterneraProxyWeb.PipelinesLive.Plugins.ReturnEditor do
  @moduledoc """
  Editor for a Return step's settings (`AlterneraProxy.Plugins.Return`),
  mounted by the pipeline editor once per step: **Result**, a choice
  between a **Value** (a template, `value`) and **From** (a place of the
  exchange or an earlier step's output, `from`, picked with the
  `LocationPicker` as a source). The plugin takes one of the two, so a
  switch drops the other: to Value it starts empty, to From it starts at
  the side's whole body.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings` (with the step's side in `direction`), `errors`, `read_only`,
  `json_paths`, `name_hints`, `steps_before` and `notify` (it ignores the
  others). The choice and the value report through `change` (`_target`
  naming the field), the picker through `location`. The settings go to
  the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.ByMatch
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugins.Return
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields

  @modes [{"Value", "value"}, {"From", "from"}]

  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-sm"

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:configured, fn -> %{} end)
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
      "ReturnEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    settings = settings(socket.assigns.settings)

    case {String.replace_prefix(name, socket.assigns.prefix <> "-", ""), Map.fetch!(params, name)} do
      {"mode", "value"} ->
        put_settings(socket, settings |> Map.delete("from") |> Map.put_new("value", ""))

      {"mode", "from"} ->
        from = %{"in" => LocationPicker.default_body("source", side(settings))}
        put_settings(socket, settings |> Map.delete("value") |> Map.put_new("from", from))

      {"value", value} when is_binary(value) ->
        put_settings(socket, settings |> Map.delete("from") |> Map.put("value", value))

      {field, value} ->
        Logger.warning("ReturnEditor ignored a change of #{field} to #{inspect(value)}")
        {:noreply, socket}
    end
  end

  def handle_event("change", params, socket) do
    Logger.warning("ReturnEditor ignored a change of #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # From: the kind select or the name/path field. The picker drops a
  # source that is the side's whole body; Return stores it explicitly.
  def handle_event("location", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    side = side(settings)

    case LocationPicker.changed(params, prefix, %{"source" => settings["from"]}, side) do
      {:ok, changed} ->
        from =
          Map.get(changed, "source", %{"in" => LocationPicker.default_body("source", side)})

        put_settings(socket, settings |> Map.delete("value") |> Map.put("from", from))

      :error ->
        Logger.warning("ReturnEditor ignored a location change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ReturnEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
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

  # Only the keys the plugin reads, string keys.
  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(~w(direction from value))
  end

  defp settings(_settings), do: %{}

  defp mode(%{"from" => _from}), do: "from"
  defp mode(_settings), do: "value"

  defp side(%{"direction" => "response"}), do: "response"
  # The own Implementation steps, which read and write both messages.
  defp side(%{"direction" => "answer"}), do: "answer"
  defp side(_settings), do: "request"

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: ""

  @impl true
  def render(assigns) do
    # The From Configuration fields' context (`ByMatch.context/3`).
    assigns =
      assign(
        assigns,
        :by_match,
        ByMatch.context(Return, assigns[:configured], assigns[:settings])
      )

    settings = settings(assigns.settings)

    assigns =
      assign(assigns,
        mode: mode(settings),
        modes: @modes,
        value: text(settings["value"]),
        template_suggestions: TemplateSuggestions.for_step(assigns),
        picker_settings: %{"source" => settings["from"]},
        side: side(settings),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        input_class: @input_class,
        select_class: @select_class
      )

    ~H"""
    <div id={@id} data-step-editor="return" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Ends a called pipeline's flow: the value is the result of the Call step that ran it, and the steps after this one do not run. In a pipeline that is not being called it ends this side's steps, and the value is not used.
        </p>
        <div>
          <label for={"#{@prefix}-mode"} class={label_class()}>Result</label>
          <select
            id={"#{@prefix}-mode"}
            name={"#{@prefix}-mode"}
            phx-change="change"
            phx-target={@myself}
            class={@select_class}
          >
            {Phoenix.HTML.Form.options_for_select(@modes, @mode)}
          </select>
        </div>
        <div :if={@mode == "value"}>
          <label for={"#{@prefix}-value"} class={label_class()}>Value</label>
          <.suggest_input
            id={"#{@prefix}-value"}
            name={"#{@prefix}-value"}
            value={@value}
            mode="template"
            suggestions={@template_suggestions}
            {ByMatch.field(@by_match, "value", fallback: value_placeholder())}
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            class={[@input_class, "font-mono"]}
          />
        </div>
        <LocationPicker.grid :if={@mode == "from"} id={"#{@prefix}-locations"}>
          <LocationPicker.picker
            prefix={@prefix}
            role="source"
            label="From"
            error={LocationPicker.error_for(@errors, "source")}
            side={@side}
            settings={@picker_settings}
            hints={@location_hints}
            target={@myself}
            input_class={@input_class}
            steps_before={@steps_before}
          />
        </LocationPicker.grid>
      </div>
    </div>
    """
  end

  defp value_placeholder, do: "a template: ${input.name}, ${steps.id.body}, ${var.name}"

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"
end
