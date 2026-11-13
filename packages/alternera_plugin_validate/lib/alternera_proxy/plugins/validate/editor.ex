defmodule AlterneraProxy.Plugins.Validate.Editor do
  @moduledoc """
  Editor for a Validate JSON step's settings (`AlterneraProxy.Plugins.Validate`),
  mounted by the pipeline editor once per step:

    * **JSON Schema**, a textarea holding the schema as JSON. Text that
      parses as a JSON object is the step's `schema`; any other text is
      kept as typed, shown with the parse problem under the field, and
      refused by name on save.
    * **On mismatch**, Fail or Continue (`on_invalid`): stored only as
      `"continue"`, the key left out for the default, Fail. While a
      Configuration step may set it (`Editor.ByMatch`), a first choice
      "From Configuration (fail the step)" leaves it out and Fail is
      stored, so the step's own choice wins. With Continue
      a mismatch does not fail the step; it writes `valid` and `errors`
      where the To rows say, for later steps to read.
    * **To** (`targets`), the `TargetList` of `Plugins.Validate.outputs/0`
      (`valid`, `errors`): none by default, and left out of the settings
      while there are none.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings` (with the step's side in `direction`), `errors`,
  `read_only`, `json_paths`, `name_hints` and `notify` (it ignores the
  others). The schema and On mismatch report as they change (`change`,
  `_target` naming the field), the To list through `targets`,
  `add_target` and `remove_target`. The settings go to the pipeline
  editor with `Plugin.Editor.notify_step_settings_changed/2`.
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor

  alias AlterneraProxy.Plugin.Editor.ByMatch
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugins.Validate

  @input_class "alternera-input-sm w-full font-mono"
  @row_input_class "w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
  @select_class "alternera-input-sm"

  @placeholder ~s({"type": "object", "required": ["id"]})

  @on_invalid [{"Fail the step", "fail"}, {"Continue", "continue"}]

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:parse_error, fn -> nil end)
     |> assign_new(:json_paths, fn -> %{} end)
     |> assign_new(:name_hints, fn -> %{} end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ValidateEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    case {String.replace_prefix(name, socket.assigns.prefix <> "-", ""), Map.fetch!(params, name)} do
      {"schema", text} when is_binary(text) ->
        {schema, parse_error} = parse(text)
        settings = Map.put(settings(socket.assigns.settings), "schema", schema)
        socket |> assign(:parse_error, parse_error) |> put_settings(settings)

      {"on-invalid", "continue"} ->
        put_settings(socket, Map.put(settings(socket.assigns.settings), "on_invalid", "continue"))

      {"on-invalid", "fail"} ->
        put_settings(socket, put_fail(settings(socket.assigns.settings)))

      {"on-invalid", ""} ->
        put_settings(socket, Map.delete(settings(socket.assigns.settings), "on_invalid"))

      {field, value} ->
        Logger.warning("ValidateEditor ignored a change of #{field} to #{inspect(value)}")
        {:noreply, socket}
    end
  end

  def handle_event("change", params, socket) do
    Logger.warning("ValidateEditor ignored a change of #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # A To row's output or location.
  def handle_event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    case TargetList.changed(params, prefix, rows(settings), side(settings), Validate.outputs()) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("ValidateEditor ignored a To row change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("add_target", _params, socket) do
    settings = settings(socket.assigns.settings)
    put_settings(socket, put_rows(settings, TargetList.add(rows(settings), Validate.outputs())))
  end

  def handle_event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("ValidateEditor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ValidateEditor ignored #{event}: #{inspect(Map.keys(params))}")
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

  # The schema as typed: a JSON object, or the text with what is wrong.
  defp parse(text) do
    case Jason.decode(text) do
      {:ok, %{} = schema} -> {schema, nil}
      {:ok, _other} -> {text, "the schema must be a JSON object"}
      {:error, %Jason.DecodeError{} = error} -> {text, "not JSON: " <> Exception.message(error)}
    end
  end

  # Only the keys the plugin reads, string keys; `on_invalid` only when it
  # is not the default, `targets` only when it has rows.
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    settings
    |> Map.take(["direction", "schema", "on_invalid", "targets"])
    |> then(&if(&1["on_invalid"] == "fail", do: put_fail(&1), else: &1))
    |> put_rows(TargetList.rows(settings, Validate.outputs()))
  end

  defp settings(_settings), do: %{}

  # Fail is the default: stored as nothing, unless a Configuration step may
  # set `on_invalid`, where nothing means "From Configuration".
  defp put_fail(settings) do
    if ByMatch.configurable?(Validate, "on_invalid"),
      do: Map.put(settings, "on_invalid", "fail"),
      else: Map.delete(settings, "on_invalid")
  end

  defp on_invalid_default,
    do: if(ByMatch.configurable?(Validate, "on_invalid"), do: "", else: "fail")

  defp on_invalid_options do
    case ByMatch.choice_label(Validate, "on_invalid", "fail the step") do
      nil -> @on_invalid
      label -> [{label, ""} | @on_invalid]
    end
  end

  defp rows(settings), do: TargetList.rows(settings, Validate.outputs())

  defp put_rows(settings, []), do: Map.delete(settings, "targets")
  defp put_rows(settings, rows), do: Map.put(settings, "targets", rows)

  defp side(%{"direction" => "response"}), do: "response"
  # The own Implementation steps, which may write the response.
  defp side(%{"direction" => "answer"}), do: "answer"
  defp side(_settings), do: "request"

  defp schema_text(%{"schema" => %{} = schema}), do: Jason.encode!(schema, pretty: true)
  defp schema_text(%{"schema" => text}) when is_binary(text), do: text
  defp schema_text(_settings), do: ""

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)

    assigns =
      assign(assigns,
        text: schema_text(settings),
        on_invalid: Map.get(settings, "on_invalid", on_invalid_default()),
        on_invalid_options: on_invalid_options(),
        rows: rows(settings),
        side: side(settings),
        outputs: Validate.outputs(),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        input_class: @input_class,
        row_input_class: @row_input_class,
        select_class: @select_class,
        placeholder: @placeholder
      )

    ~H"""
    <div id={@id} data-step-editor="validate" class="group/code">
      <.section_toggle id={@id}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-2 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Checks the body of this section's message against a JSON Schema (draft 4, 6 or 7). A body that does not match, is not JSON or could not be held fails with type validation and status 400 on a request, 502 on a response, which On error can answer with.
        </p>
        <label
          for={"#{@prefix}-schema"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          JSON Schema
        </label>
        <textarea
          id={"#{@prefix}-schema"}
          name={"#{@prefix}-schema"}
          rows="8"
          spellcheck="false"
          placeholder={@placeholder}
          phx-change="change"
          phx-debounce="400"
          phx-target={@myself}
          disabled={@read_only}
          class={@input_class}
        >{@text}</textarea>
        <p
          :if={@parse_error}
          id={"#{@prefix}-schema-error"}
          class="text-xs text-red-600 dark:text-red-400"
        >
          {@parse_error}
        </p>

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
            class={@select_class}
          >
            {Phoenix.HTML.Form.options_for_select(@on_invalid_options, @on_invalid)}
          </select>
          <p id={"#{@prefix}-on-invalid-help"} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Continue does not fail the step on a mismatch: it writes Valid (false) and Errors where the To rows say, for later steps to read. A match writes Valid true and no errors either way.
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
