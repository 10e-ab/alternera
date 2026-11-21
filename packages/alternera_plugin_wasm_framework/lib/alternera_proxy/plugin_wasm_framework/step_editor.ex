defmodule AlterneraProxy.PluginWasmFramework.StepEditor do
  @moduledoc """
  The step editor every language step shares, laid out as Script's
  editor is, so what a user knows of it carries over. A language plugin's
  editor is a thin LiveComponent that hands its `%Language{}` and its
  callbacks here, as Camel's hands its `%PluginHosts.StepEditor{}` to the
  plugin hosts' editor:

      defmodule AlterneraProxy.Plugins.JavaScript.Editor do
        use Phoenix.LiveComponent

        alias AlterneraProxy.PluginWasmFramework.StepEditor
        alias AlterneraProxy.Plugins.JavaScript

        @impl true
        def update(assigns, socket),
          do: StepEditor.update(JavaScript.language(), assigns, socket)

        @impl true
        def handle_event(event, params, socket),
          do: StepEditor.handle_event(JavaScript.language(), event, params, socket)

        @impl true
        def handle_async(name, result, socket),
          do: StepEditor.handle_async(JavaScript.language(), name, result, socket)

        @impl true
        def render(assigns), do: StepEditor.render(JavaScript.language(), assigns)
      end

  ## What it shows

  Top to bottom, every DOM id and input name starting with `prefix`:

    * **Help** (`<prefix>-help-section`, `Plugin.Editor.disclosure/1`,
      its state remembered per plugin), the language's own `help`
      component, given `direction` and `prefix`; none when `help` is nil.
    * **Configuration** (`Plugin.Editor.section_toggle/1`, `<prefix>-code`),
      holding the rest.
    * **Body** (`<prefix>-reads-body`): Full body or Head only, the
      `reads_body` setting (`set_reads_body`), with a note under it on
      what each holds. Absent means Full body, so only `false` is stored.
    * **Memory limit** (`<prefix>-memory-mode`): Flat or Body ×
      (`set_memory_mode`), and its number beside it, MiB under Flat
      (`<prefix>-memory-mib`), a multiple of the body under Body ×
      (`<prefix>-memory-factor`), reported as `memory_value`. Body × is
      disabled while Head only; switching to Head only from Body × also
      goes back to Flat. The `memory_limit` setting is dropped while it is
      the default, Flat 4 MiB (`MemoryLimit.default/0`); a typed value
      that is no whole number is stored as typed, so the save refuses it
      by name. The node's ceiling and Body ×'s floor are in the note
      under it (`<prefix>-memory-note`), and a refusal about the setting
      under that (`<prefix>-memory-error`).
    * `<prefix>-language`: the language's name.
    * **To** (`to_section/1`), as Script's: **Returned value**, one place
      for what the script returns or none (**Don't write it**,
      **Write it**), and **Named values**, each copied to a variable by a
      row of its own (**Copy a value to a variable**), through the To
      list's events (`targets`, `add_target`, `add_result`, `add_named`,
      `remove_target`, `TargetList`). The list is stored in the shape a
      step had before when it fits: nothing for the default row, a single
      `target` for one Result row elsewhere, `targets` otherwise, an
      empty `targets` when no row is left.
    * **Source** (`<prefix>-source`): the textarea under the proxy's code
      editor (the `LuaEditor` hook, `data-language` the language's
      `editor_mode`), reported as typed (`change`, debounced 500 ms).
      **Format** is offered when the language names a `format_worker`.
      The check's messages that are neither the memory limit's nor the
      To list's stand under it (`<prefix>-check`) while the save has
      refused nothing.

  ## Checks

  Every change of the settings is checked at once with
  `Language.load_step/2`, which checks them all without compiling the
  source. A changed source is also compiled, off the LiveView
  (`start_async(:check_source, …)` running `Language.check/2`), and so is
  the source a step opens with and one the pipeline editor replaces
  (which reaches the code editor as the `"lua_editor:set"` event); a
  result for a source that is no longer the current one is dropped. The
  messages that name a line (`line N: …`), from the save's `errors` when
  there are any, else from both checks, go to the code editor as
  `data-diagnostics`, a JSON list of `%{line, message}`, each line marked.

  ## Assigns

  From the pipeline editor: `id`, `prefix`, `node_key`, `settings` (with
  the section's side in `direction`), `errors`, `read_only`,
  `json_paths`, `name_hints`, `step_id` and `notify`; it ignores the
  others. New settings go back with
  `Plugin.Editor.notify_step_settings_changed/2`, only when they changed,
  holding the framework's keys alone (`direction`, `source`, `target` or
  `targets`, `reads_body`, `memory_limit`). A read-only editor refuses
  every event and logs it.
  """
  use Phoenix.Component

  import AlterneraProxy.Plugin.Editor
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  require Logger
  require Phoenix.LiveView

  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.PluginWasmFramework.Language
  alias AlterneraProxy.PluginWasmFramework.MemoryLimit
  alias Phoenix.LiveView.JS
  alias Phoenix.LiveView.TagEngine

  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-sm"

  ## update

  @doc "The LiveComponent's `update/2`."
  def update(%Language{} = lang, assigns, socket) do
    first? = not Map.has_key?(socket.assigns, :settings)

    # A source the pipeline editor replaced (an undo, another member of
    # the draft) is not the one the code editor holds.
    replaced? =
      Map.has_key?(assigns, :settings) and not first? and
        source_of(assigns.settings) != source_of(socket.assigns.settings)

    socket =
      socket
      |> assign(assigns)
      |> assign_new(:settings, fn -> %{} end)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:json_paths, fn -> %{} end)
      |> assign_new(:name_hints, fn -> %{} end)
      |> assign_new(:step_id, fn -> nil end)
      |> assign_new(:check, fn -> nil end)
      |> assign_new(:checked_settings, fn -> nil end)
      |> assign_new(:compile, fn -> nil end)
      |> assign_new(:compiled_for, fn -> nil end)
      |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])
      |> assign_new(:editor_src, fn -> static_path(socket, "/assets/js/lua_editor.js") end)
      |> assign_new(:format_worker_src, fn ->
        lang.format_worker && static_path(socket, lang.format_worker)
      end)
      |> recheck(lang)

    socket = if first? or replaced?, do: start_compile(socket, lang), else: socket

    # The code editor over the textarea takes a replaced source from this
    # event, whatever it holds (assets/js/hooks/lua_editor.js).
    if replaced? do
      {:ok,
       Phoenix.LiveView.push_event(socket, "lua_editor:set", %{
         id: "#{socket.assigns.prefix}-source",
         source: source_of(socket.assigns.settings)
       })}
    else
      {:ok, socket}
    end
  end

  defp static_path(socket, path), do: Phoenix.VerifiedRoutes.static_path(socket, path)

  ## Checks

  # The settings as they stand, checked without compiling the source
  # (`Language.load_step/2`), when they changed since the last check.
  defp recheck(socket, lang) do
    settings = settings(socket.assigns.settings)

    if settings == socket.assigns.checked_settings do
      socket
    else
      assign(socket, check: check(lang, settings), checked_settings: settings)
    end
  end

  @doc """
  What `Language.load_step/2` refuses in `settings`, nil for nothing:
  the editor's check of the settings as they are edited.
  """
  @spec check(Language.t(), map()) :: [String.t()] | nil
  def check(%Language{} = lang, settings) do
    case Language.load_step(lang, settings) do
      {:ok, _opts, _warnings} ->
        nil

      # Shown to the user under the field as they type; not a fault of
      # the system, so debug, not a warning per keystroke.
      {:error, messages} ->
        Logger.debug(
          "#{lang.name} editor: the settings as edited are refused: #{Enum.join(messages, "; ")}"
        )

        messages
    end
  end

  # Compiles the current source off the LiveView; a blank one has nothing
  # to compile. The result names the source it is for (`handle_async/4`).
  defp start_compile(socket, lang) do
    source = source_of(socket.assigns.settings)

    if String.trim(source) == "" do
      assign(socket, compile: nil, compiled_for: nil)
    else
      socket
      |> assign(:compiled_for, source)
      |> Phoenix.LiveView.start_async(:check_source, fn ->
        {source, Language.check(lang, source)}
      end)
    end
  end

  @doc "The LiveComponent's `handle_async/3`: a compile check's result."
  def handle_async(%Language{} = lang, :check_source, result, socket) do
    current = source_of(socket.assigns.settings)

    case result do
      {:ok, {^current, :ok}} ->
        {:noreply, assign(socket, :compile, nil)}

      {:ok, {^current, {:error, messages}}} ->
        {:noreply,
         assign(socket, :compile, Enum.map(messages, &"#{lang.name} does not compile: #{&1}"))}

      {:ok, {_older, _outcome}} ->
        {:noreply, socket}

      {:exit, reason} ->
        Logger.error("#{lang.name} editor: the source check crashed: #{inspect(reason)}")
        {:noreply, assign(socket, :compile, ["The source could not be checked."])}
    end
  end

  def handle_async(%Language{} = lang, name, _result, socket) do
    Logger.warning("#{lang.name} editor ignored the async result #{inspect(name)}")
    {:noreply, socket}
  end

  ## Events

  @doc "The LiveComponent's `handle_event/3`."
  def handle_event(%Language{} = lang, event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "#{lang.name} editor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # The source's change. The payload carries the whole pipeline form;
  # `_target` names the input that changed.
  def handle_event(%Language{} = lang, "change", params, socket) do
    prefix = socket.assigns.prefix
    name = "#{prefix}-source"

    case params do
      %{"_target" => [^name], ^name => value} when is_binary(value) ->
        settings = Map.put(settings(socket.assigns.settings), "source", value)
        {:noreply, socket} = put_settings(socket, lang, settings)
        {:noreply, start_compile(socket, lang)}

      _other ->
        Logger.warning("#{lang.name} editor ignored a field change: #{inspect(Map.keys(params))}")

        {:noreply, socket}
    end
  end

  # Full body or Head only. Head only takes Body × with it: a step that
  # holds no body has nothing to multiply.
  def handle_event(%Language{} = lang, "set_reads_body", %{"reads_body" => value}, socket)
      when value in ["true", "false"] do
    put_settings(socket, lang, put_reads_body(settings(socket.assigns.settings), value == "true"))
  end

  def handle_event(%Language{} = lang, "set_memory_mode", %{"mode" => mode}, socket)
      when mode in ["flat", "body"] do
    settings = settings(socket.assigns.settings)

    case put_memory_mode(settings, mode, lang.body_factor) do
      {:ok, settings} ->
        put_settings(socket, lang, settings)

      {:error, reason} ->
        Logger.warning("#{lang.name} editor set_memory_mode #{mode} refused: #{reason}")
        {:noreply, socket}
    end
  end

  # The number beside the memory mode, as typed.
  def handle_event(%Language{} = lang, "memory_value", params, socket) do
    prefix = socket.assigns.prefix
    settings = settings(socket.assigns.settings)

    with [name] <- Map.get(params, "_target"),
         {:ok, field} <- memory_field(name, prefix),
         value when is_binary(value) <- Map.get(params, name) do
      put_settings(socket, lang, put_memory_value(settings, field, value))
    else
      _other ->
        Logger.warning(
          "#{lang.name} editor ignored a memory limit change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  def handle_event(%Language{} = lang, event, params, socket)
      when event in ~w(targets add_target add_result add_named remove_target),
      do: target_event(lang, event, params, socket)

  def handle_event(%Language{} = lang, event, params, socket) do
    Logger.warning("#{lang.name} editor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp memory_field(name, prefix) do
    cond do
      name == "#{prefix}-memory-mib" -> {:ok, "mib"}
      name == "#{prefix}-memory-factor" -> {:ok, "factor"}
      true -> :error
    end
  end

  # A To row's output, key or location (`TargetList`).
  defp target_event(lang, "targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    case TargetList.changed(params, prefix, rows(settings), settings["direction"], outputs()) do
      {:ok, rows} ->
        put_settings(socket, lang, put_rows(settings, rows))

      :error ->
        Logger.warning(
          "#{lang.name} editor ignored a To row change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  defp target_event(lang, "add_target", _params, socket) do
    settings = settings(socket.assigns.settings)

    # From an empty list, the first row is the default Result row: the step
    # writes its body again.
    rows =
      case rows(settings) do
        [] -> [default_row(settings["direction"])]
        rows -> TargetList.add(rows, outputs())
      end

    put_settings(socket, lang, put_rows(settings, rows))
  end

  # The returned value written again: its row, to the side's whole body,
  # first in the list.
  defp target_event(lang, "add_result", _params, socket) do
    settings = settings(socket.assigns.settings)
    rows = rows(settings)

    if Enum.any?(rows, &result_row?/1),
      do: {:noreply, socket},
      else:
        put_settings(
          socket,
          lang,
          put_rows(settings, [default_row(settings["direction"]) | rows])
        )
  end

  # A named value copied to a variable: an `outputs` row with nothing
  # filled in (an empty name copies them all).
  defp target_event(lang, "add_named", _params, socket) do
    settings = settings(socket.assigns.settings)
    row = %{"output" => "outputs", "to" => %{"in" => "vars", "name" => ""}}
    put_settings(socket, lang, put_rows(settings, rows(settings) ++ [row]))
  end

  defp target_event(lang, "remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, lang, put_rows(settings, rows))

      :error ->
        Logger.warning("#{lang.name} editor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  defp target_event(lang, event, params, socket) do
    Logger.warning("#{lang.name} editor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # The pipeline editor hears of a change only when the settings changed,
  # and every change is checked at once.
  defp put_settings(socket, lang, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      notify_step_settings_changed(socket.assigns, settings)
      {:noreply, socket |> assign(:settings, settings) |> recheck(lang)}
    end
  end

  ## Settings

  @doc """
  The settings the editor keeps and sends: string keys, the framework's
  keys only (`direction`, `source`, `target` or `targets`, `reads_body`,
  `memory_limit`), the direction as given.
  """
  @spec settings(term()) :: map()
  def settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    base = %{
      "direction" => Map.get(settings, "direction", "request"),
      "source" => Map.get(settings, "source") || ""
    }

    base = Map.merge(base, Map.take(settings, ["reads_body", "memory_limit"]))

    case settings do
      %{"targets" => rows} when is_list(rows) -> Map.put(base, "targets", rows)
      %{"target" => %{} = target} -> Map.put(base, "target", target)
      _none -> base
    end
  end

  def settings(_settings), do: settings(%{})

  @doc """
  `settings` with Full body (`true`: the key dropped, its default) or
  Head only (`false`); Head only from Body × goes back to Flat 4 MiB too.
  """
  @spec put_reads_body(map(), boolean()) :: map()
  def put_reads_body(settings, true), do: Map.delete(settings, "reads_body")

  def put_reads_body(settings, false) do
    settings = Map.put(settings, "reads_body", false)

    if memory_mode(settings) == "body",
      do: Map.delete(settings, "memory_limit"),
      else: settings
  end

  @doc """
  `settings` with the memory mode `"flat"` (back to Flat 4 MiB, the key
  dropped) or `"body"` (Body × at `factor`, the language's
  `body_factor`). The mode already set stays as it is; Body × is refused
  while Head only.
  """
  @spec put_memory_mode(map(), String.t(), pos_integer()) :: {:ok, map()} | {:error, String.t()}
  def put_memory_mode(settings, mode, factor \\ MemoryLimit.default_factor()) do
    cond do
      memory_mode(settings) == mode ->
        {:ok, settings}

      mode == "flat" ->
        {:ok, Map.delete(settings, "memory_limit")}

      not reads_body?(settings) ->
        {:error, "Body × needs the step to hold its body"}

      true ->
        {:ok,
         Map.put(settings, "memory_limit", %{
           "mode" => "body",
           "factor" => factor
         })}
    end
  end

  @doc """
  `settings` with the memory limit's number (`"mib"` under Flat,
  `"factor"` under Body ×) as typed (`Plugin.Editor.put_number/3`): a
  whole number, else the text as typed, so the save refuses it by name.
  Flat at its default, 4 MiB or blank, drops the setting.
  """
  @spec put_memory_value(map(), String.t(), String.t()) :: map()
  def put_memory_value(settings, field, value) do
    mode = if field == "factor", do: "body", else: "flat"
    limit = put_number(%{"mode" => mode}, field, value)

    if limit == %{"mode" => "flat"} or
         MemoryLimit.parse(limit, true) == {:ok, MemoryLimit.default()},
       do: Map.delete(settings, "memory_limit"),
       else: Map.put(settings, "memory_limit", limit)
  end

  defp default_mib(limit) do
    {:flat, mib} = MemoryLimit.default()
    if is_map(limit), do: Map.get(limit, "mib", mib), else: mib
  end

  defp memory_mode(settings) do
    case settings["memory_limit"] do
      %{"mode" => "body"} -> "body"
      _flat -> "flat"
    end
  end

  defp reads_body?(settings), do: settings["reads_body"] != false

  defp source_of(settings), do: settings(settings)["source"]

  defp outputs, do: Language.outputs()

  # The To rows: the stored ones (a `target` as one Result row), an
  # explicit empty list as none, or, without either key, the one Result
  # row the step writes by default.
  defp rows(%{"targets" => []}), do: []

  defp rows(settings) do
    case TargetList.rows(settings, outputs()) do
      [] -> [default_row(settings["direction"])]
      rows -> rows
    end
  end

  defp default_row(side),
    do: %{"output" => "body", "to" => %{"in" => LocationPicker.default_body("target", side)}}

  # The rows stored in the shape the step had before when they fit one:
  # nothing for the default Result row, a single `target` for one Result
  # row elsewhere, the list otherwise; no row at all is an explicit empty
  # list (the step writes nothing).
  defp put_rows(settings, rows) do
    settings = Map.drop(settings, ["target", "targets"])
    default = default_row(settings["direction"])

    case rows do
      [] ->
        Map.put(settings, "targets", [])

      [^default] ->
        settings

      [%{"output" => "body", "to" => %{} = to} = row] when map_size(row) == 2 ->
        Map.put(settings, "target", to)

      rows ->
        Map.put(settings, "targets", rows)
    end
  end

  defp result_row?(row), do: row["output"] == "body"

  # A named value's row offers the places a value is handed on through; a
  # row stored with another place keeps it, shown and marked.
  @handed_on ["vars", "outer", "context", "response_status"]

  defp named_kinds(row, side, outputs) do
    all = TargetList.kinds(row, side, outputs)
    current = get_in(row, ["to", "in"])
    Enum.filter(all, fn {kind, _label} -> kind in @handed_on or kind == current end)
  end

  defp handed_on?(row), do: get_in(row, ["to", "in"]) in [nil | @handed_on]

  ## Messages

  # A message about the memory limit: "<Name> Memory limit: …" as the
  # framework words it, or with a colon after the name, or bare.
  defp memory_message?(lang, message),
    do: Regex.match?(~r/^(?:#{Regex.escape(lang.name)}:? )?Memory limit:/, to_string(message))

  defp memory_words(lang, message),
    do: Regex.replace(~r/^#{Regex.escape(lang.name)}:? (?=Memory limit:)/, to_string(message), "")

  # The To list's own messages: a row's (`Targets.row_error/1`), the
  # single target's, the one Result row's, or one about the quoted
  # `"targets"` / `"target"` keys.
  defp to_message?(lang, message) do
    name = Regex.escape(lang.name)

    Targets.row_error(message) != nil or
      Regex.match?(
        ~r/^(?:#{name} target: |#{name}: the returned value goes|(?:#{name}: )?.*"targets?")/,
        to_string(message)
      )
  end

  defp to_words(lang, message, rows) do
    message
    |> to_string()
    |> String.replace_prefix("#{lang.name}: ", "")
    |> then(
      &Regex.replace(~r/^To row (\d+)(?: \([^)]*\))?: /, &1, fn _all, at ->
        row_label(rows, at) <> ": "
      end)
    )
    |> then(
      &Regex.replace(~r/\brow (\d+)\b/, &1, fn _all, at ->
        <<first::utf8, rest::binary>> = row_label(rows, at)
        String.downcase(<<first::utf8>>) <> rest
      end)
    )
  end

  defp row_label(rows, at) do
    case Enum.at(rows, String.to_integer(at) - 1) do
      %{"output" => "body"} -> "The returned value"
      %{"key" => key} when is_binary(key) and key != "" -> "Named value #{key}"
      %{"output" => "outputs"} -> "All named values"
      _other -> "Row #{at}"
    end
  end

  @doc """
  The code editor's marks: every message naming a line (`line 3:
  Unexpected token`), as JSON `[{"line": 3, "message": "Unexpected
  token"}]`, `"[]"` without any.
  """
  @spec diagnostics([String.t()]) :: String.t()
  def diagnostics(messages) do
    messages
    |> Enum.flat_map(fn message ->
      case Regex.run(~r/line (\d+): (.*)/s, to_string(message)) do
        [_all, line, text] -> [%{line: String.to_integer(line), message: text}]
        nil -> []
      end
    end)
    |> Jason.encode!()
  end

  ## render

  @doc "The LiveComponent's `render/1`."
  def render(%Language{} = lang, assigns) do
    settings = settings(assigns.settings)
    rows = rows(settings)
    checked = (assigns.check || []) ++ (assigns.compile || [])
    messages = if assigns.errors != [], do: assigns.errors, else: checked
    {memory_messages, messages_rest} = Enum.split_with(messages, &memory_message?(lang, &1))
    {to_messages, source_messages} = Enum.split_with(messages_rest, &to_message?(lang, &1))
    # A row's own messages go to its picker; the rest stay under the list.
    {row_errors, to_messages} =
      TargetList.row_errors(to_messages, length(rows), &to_words(lang, &1, rows))

    reads_body? = reads_body?(settings)
    memory_mode = memory_mode(settings)
    limit = settings["memory_limit"]

    assigns =
      assign(assigns,
        lang: lang,
        plugin_id: lang.plugin.__plugin__().id,
        direction: settings["direction"],
        source: settings["source"],
        input_class: @input_class,
        select_class: @select_class,
        rows: rows,
        result_at: Enum.find_index(rows, &result_row?/1),
        named: for({row, at} <- Enum.with_index(rows), not result_row?(row), do: {row, at}),
        to_messages: Enum.map(to_messages, &to_words(lang, &1, rows)),
        row_errors: row_errors,
        step_messages: messages,
        memory_messages: Enum.map(memory_messages, &memory_words(lang, &1)),
        source_messages: source_messages,
        outputs: outputs(),
        max_kib: div(Language.max_source_bytes(), 1024),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        reads_body?: reads_body?,
        memory_mode: memory_mode,
        memory_mib: default_mib(limit),
        memory_factor: if(is_map(limit), do: Map.get(limit, "factor"), else: lang.body_factor),
        # The note's multiple: the one set, or the default while what is
        # typed is no whole number (the save names that).
        note_factor:
          case limit do
            %{"factor" => factor} when is_integer(factor) -> factor
            _default -> lang.body_factor
          end,
        ceiling_mib: MemoryLimit.ceiling_mib(),
        floor_mib: MemoryLimit.floor_mib(),
        diagnostics: diagnostics(messages)
      )

    ~H"""
    <div id={@id} data-step-editor="language" class="space-y-2">
      <.disclosure
        :if={@lang.help}
        id={"#{@prefix}-help-section"}
        label="Help"
        remember={"pipelineEditor.help.#{@plugin_id}"}
      >
        {TagEngine.component(
          @lang.help,
          [direction: @direction, prefix: @prefix],
          {__MODULE__, __ENV__.function, __ENV__.file, __ENV__.line}
        )}
      </.disclosure>

      <div id={"#{@prefix}-code"} class="group/code">
        <.section_toggle id={"#{@prefix}-code"}>Configuration</.section_toggle>
        <div id={"#{@prefix}-code-content"} class="mt-2 space-y-4 group-data-[collapsed]/code:hidden">
          <div id={"#{@prefix}-reads-body"} role="radiogroup" aria-label="Body" class="space-y-1">
            <div class="alternera-segmented">
              <button
                :for={{value, label} <- [{true, "Full body"}, {false, "Head only"}]}
                type="button"
                id={"#{@prefix}-reads-body-#{value}"}
                role="radio"
                aria-checked={to_string(@reads_body? == value)}
                phx-click="set_reads_body"
                phx-value-reads_body={to_string(value)}
                phx-target={@myself}
                class="alternera-segment px-3"
              >
                {label}
              </button>
            </div>
            <p id={"#{@prefix}-reads-body-note"} class="text-xs text-gray-600 dark:text-gray-300">
              <%= if @reads_body? do %>
                <span class="font-medium">Holds the body:</span>
                the whole body is read first, up to the tenant's limit, and the script runs once with it.
              <% else %>
                <span class="font-medium">Head only:</span>
                runs on the head and holds no body, so the script cannot read it. A returned value that goes to the whole body replaces it unread.
              <% end %>
            </p>
          </div>

          <div id={"#{@prefix}-memory"} class="space-y-1">
            <span
              id={"#{@prefix}-memory-label"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              Memory limit
            </span>
            <div class="flex flex-wrap items-center gap-2">
              <div
                id={"#{@prefix}-memory-mode"}
                role="radiogroup"
                aria-label="Memory limit"
                class="alternera-segmented"
              >
                <button
                  type="button"
                  id={"#{@prefix}-memory-mode-flat"}
                  role="radio"
                  aria-checked={to_string(@memory_mode == "flat")}
                  phx-click="set_memory_mode"
                  phx-value-mode="flat"
                  phx-target={@myself}
                  class="alternera-segment px-3"
                >
                  Flat
                </button>
                <button
                  type="button"
                  id={"#{@prefix}-memory-mode-body"}
                  role="radio"
                  aria-checked={to_string(@memory_mode == "body")}
                  phx-click="set_memory_mode"
                  phx-value-mode="body"
                  phx-target={@myself}
                  disabled={not @reads_body?}
                  title={!@reads_body? && "Body × needs the step to hold its body"}
                  class="alternera-segment px-3"
                >
                  Body ×
                </button>
              </div>
              <span
                :if={@memory_mode == "flat"}
                class="inline-flex items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
              >
                <input
                  type="number"
                  id={"#{@prefix}-memory-mib"}
                  name={"#{@prefix}-memory-mib"}
                  value={@memory_mib}
                  min="1"
                  max={@ceiling_mib}
                  step="1"
                  aria-label="Memory limit in MiB"
                  aria-invalid={@memory_messages != [] && "true"}
                  phx-change="memory_value"
                  phx-debounce="500"
                  phx-target={@myself}
                  class={[
                    "alternera-input-sm w-20",
                    @memory_messages != [] && "alternera-input-error"
                  ]}
                /> MiB
              </span>
              <span
                :if={@memory_mode == "body"}
                class="inline-flex items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
              >
                <input
                  type="number"
                  id={"#{@prefix}-memory-factor"}
                  name={"#{@prefix}-memory-factor"}
                  value={@memory_factor}
                  min="1"
                  step="1"
                  aria-label="Memory limit as a multiple of the body"
                  aria-invalid={@memory_messages != [] && "true"}
                  phx-change="memory_value"
                  phx-debounce="500"
                  phx-target={@myself}
                  class={[
                    "alternera-input-sm w-20",
                    @memory_messages != [] && "alternera-input-error"
                  ]}
                /> × the body
              </span>
            </div>
            <p id={"#{@prefix}-memory-note"} class="text-xs text-gray-600 dark:text-gray-300">
              <%= if @memory_mode == "body" do %>
                {@note_factor} × the body this step holds, at least {@floor_mib} MiB and at most {@ceiling_mib} MiB per call on this node.
              <% else %>
                At most {@ceiling_mib} MiB per call on this node.
              <% end %>
            </p>
            <ul
              :if={@memory_messages != []}
              id={"#{@prefix}-memory-error"}
              class="text-xs text-red-600 dark:text-red-400 space-y-1"
            >
              <li :for={message <- @memory_messages}>{message}</li>
            </ul>
          </div>

          <span id={"#{@prefix}-language"} class="block text-xs text-gray-600 dark:text-gray-300">
            Language: <span class="font-mono">{@lang.name}</span>
          </span>

          <.to_section
            prefix={@prefix}
            rows={@rows}
            result_at={@result_at}
            named={@named}
            messages={@to_messages}
            row_errors={@row_errors}
            step_errors={@step_messages}
            outputs={@outputs}
            direction={@direction}
            hints={@location_hints}
            input_class={@input_class}
            step_id={@step_id}
            myself={@myself}
          />

          <div>
            <div class="flex items-center justify-between mb-1">
              <label
                id={"#{@prefix}-source-label"}
                for={"#{@prefix}-source"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Source (at most {@max_kib} KiB)
              </label>
              <div class="flex items-center gap-1">
                <%!-- Formats the source in a Web Worker (the language's
                  `format_worker`); a line says so when it does not parse. --%>
                <button
                  :if={@format_worker_src && not @read_only}
                  type="button"
                  id={"#{@prefix}-source-format"}
                  phx-click={JS.dispatch("code-editor:format", to: "##{@prefix}-source")}
                  title={"Format the #{@lang.name} source"}
                  class="text-xs px-2 py-0.5 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
                >
                  <.icon name="hero-sparkles" class="w-3 h-3 inline mr-1" /> Format
                </button>
                <%!-- Copies the source as it stands in the field, typed but not
                  yet sent included (`CopyContent` reads a field's value). --%>
                <.copy_button
                  id={"#{@prefix}-source-copy"}
                  selector={"##{@prefix}-source"}
                  title="Copy the script"
                />
              </div>
            </div>
            <%!-- The code editor (the LuaEditor hook) draws into this element
              and hides the textarea, which stays the form's field: the hook
              writes every edit into it. Its data-* attributes reach the
              editor on each patch; data-diagnostics carries the marks. --%>
            <%!-- Resizable by its bottom edge (`alternera-code-resize`). --%>
            <div
              id={"#{@prefix}-source-cm"}
              phx-update="ignore"
              data-lua-editor
              class="alternera-code-resize"
            >
            </div>
            <textarea
              id={"#{@prefix}-source"}
              name={"#{@prefix}-source"}
              phx-change="change"
              phx-debounce="500"
              phx-target={@myself}
              phx-hook="LuaEditor"
              data-language={@lang.editor_mode}
              data-editor-parent={"#{@prefix}-source-cm"}
              data-editor-src={@editor_src}
              data-format-worker-src={@format_worker_src}
              data-format-error={"#{@prefix}-source-format-error"}
              data-format-failed={"#{@prefix}-source-format-failed"}
              data-labelled-by={"#{@prefix}-source-label"}
              data-read-only={to_string(@read_only)}
              data-diagnostics={@diagnostics}
              rows="12"
              spellcheck="false"
              autocomplete="off"
              class={[@input_class, "font-mono text-xs leading-5"]}
            >{@source}</textarea>
            <p
              id={"#{@prefix}-source-format-error"}
              hidden
              class="mt-1 text-xs text-amber-700 dark:text-amber-300"
            >
              Not valid {@lang.name}, so it was left as it is.
            </p>
            <p
              id={"#{@prefix}-source-format-failed"}
              hidden
              class="mt-1 text-xs text-amber-700 dark:text-amber-300"
            >
              The formatter could not run, so the script was left as it is.
            </p>
            <ul
              :if={@errors == [] and @source_messages != []}
              id={"#{@prefix}-check"}
              class="mt-1 text-xs text-red-600 dark:text-red-400 space-y-1"
            >
              <li :for={message <- @source_messages}>{message}</li>
            </ul>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # **To**, in two parts, as Script's. The returned value: one place, or
  # none (then later steps read it as `steps.<id>.body`). The named values
  # the script sets in `outputs`: handed to later steps as they are
  # (`steps.<id>.outputs.<name>`), and copied to a variable by a row of
  # their own. Every input keeps the To list's names
  # (`<prefix>-to-<row>-…`, rows counted in the stored list), so
  # `TargetList.changed/5` reads them as it reads the list's own rows.
  attr(:prefix, :string, required: true)
  attr(:rows, :list, required: true)
  attr(:result_at, :any, required: true)
  attr(:named, :list, required: true)
  attr(:messages, :list, required: true)

  attr(:row_errors, :map,
    default: %{},
    doc: "a row's save error by its place, shown at its picker"
  )

  attr(:step_errors, :list,
    default: [],
    doc: "the step's messages, for a picker to find its place in"
  )

  attr(:outputs, :list, required: true)
  attr(:direction, :string, required: true)
  attr(:hints, :map, required: true)
  attr(:input_class, :string, required: true)
  attr(:step_id, :any, default: nil, doc: "the step's id, for the names later steps read")
  attr(:myself, :any, required: true)

  defp to_section(assigns) do
    id =
      if is_binary(assigns.step_id) and assigns.step_id != "", do: assigns.step_id, else: "<id>"

    assigns =
      assign(assigns,
        result_row: assigns.result_at && Enum.at(assigns.rows, assigns.result_at),
        ref: "steps.#{id}"
      )

    ~H"""
    <div id={"#{@prefix}-to"} class="space-y-3">
      <div id={"#{@prefix}-returned"} class="space-y-1">
        <div class="flex items-center justify-between gap-2">
          <span class="text-xs font-medium text-gray-700 dark:text-gray-300">Returned value</span>
          <button
            :if={@result_at}
            type="button"
            id={"#{@prefix}-returned-off"}
            phx-click="remove_target"
            phx-value-row={@result_at}
            phx-target={@myself}
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            Don't write it
          </button>
        </div>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          What the script returns. For a body, the content type it sets goes with it.
        </p>
        <div :if={@result_at} id={"#{@prefix}-to-#{@result_at}"} data-output="body">
          <LocationPicker.grid id={"#{@prefix}-to-#{@result_at}-locations"}>
            <LocationPicker.picker
              prefix={"#{@prefix}-to-#{@result_at}"}
              role="target"
              label="Goes to"
              event="targets"
              kinds={TargetList.kinds(@result_row, @direction, @outputs)}
              side={@direction}
              settings={%{"target" => @result_row["to"]}}
              error={@row_errors[@result_at]}
              errors={@step_errors}
              paths={false}
              hints={@hints}
              target={@myself}
              input_class={@input_class}
            />
          </LocationPicker.grid>
        </div>
        <div :if={is_nil(@result_at)} class="flex flex-wrap items-center gap-2">
          <p id={"#{@prefix}-returned-none"} class="text-xs text-gray-700 dark:text-gray-200">
            Not written: later steps can read it as <code class="font-mono">{@ref}.body</code>.
          </p>
          <button
            type="button"
            id={"#{@prefix}-returned-on"}
            phx-click="add_result"
            phx-target={@myself}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
          >
            <.icon name="hero-plus" class="w-3 h-3" /> Write it
          </button>
        </div>
      </div>

      <div id={"#{@prefix}-named"} class="space-y-1.5">
        <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">Named values</span>
        <p id={"#{@prefix}-named-help"} class="text-xs text-gray-500 dark:text-gray-300">
          None listed: the script sets named values in its <code class="font-mono">outputs</code>
          (<code class="font-mono">outputs.order_id = 42</code>), and the steps after it read <code class="font-mono">{"#{@ref}.outputs.<name>"}</code>.
        </p>
        <div
          :for={{row, at} <- @named}
          id={"#{@prefix}-to-#{at}"}
          data-output={row["output"]}
          class="rounded border border-gray-200 dark:border-gray-700 p-2 space-y-1.5"
        >
          <div class="flex items-center gap-2">
            <span class="text-xs text-gray-700 dark:text-gray-300 shrink-0">Copy</span>
            <.suggest_input
              id={"#{@prefix}-to-#{at}-key"}
              name={"#{@prefix}-to-#{at}-key"}
              value={row["key"] || ""}
              suggestions={nil}
              placeholder="a named value (empty: all, as one object)"
              aria-label={"Named value #{at + 1}: name"}
              phx-change="targets"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "w-full font-mono"]}
              wrapper_class="flex-1 min-w-0"
            />
            <button
              type="button"
              id={"#{@prefix}-to-#{at}-remove"}
              phx-click="remove_target"
              phx-value-row={at}
              phx-target={@myself}
              aria-label={"Stop copying #{row["key"] || "the named values"}"}
              class="alternera-icon-btn p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
            >
              <.icon name="hero-trash" class="h-3 w-3" />
            </button>
          </div>
          <LocationPicker.grid id={"#{@prefix}-to-#{at}-locations"}>
            <LocationPicker.picker
              prefix={"#{@prefix}-to-#{at}"}
              role="target"
              label="To"
              event="targets"
              kinds={named_kinds(row, @direction, @outputs)}
              side={@direction}
              settings={%{"target" => row["to"]}}
              error={@row_errors[at]}
              errors={@step_errors}
              hints={@hints}
              target={@myself}
              input_class={@input_class}
            />
          </LocationPicker.grid>
          <p
            :if={not handed_on?(row)}
            id={"#{@prefix}-to-#{at}-into-message"}
            class="text-xs text-amber-700 dark:text-amber-300"
          >
            This writes into the message. Changing the message is usually the returned value's job.
          </p>
        </div>
        <button
          type="button"
          id={"#{@prefix}-to-add-named"}
          phx-click="add_named"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
        >
          <.icon name="hero-plus" class="w-3 h-3" /> Copy a value to a variable
        </button>
      </div>

      <ul
        :if={@messages != []}
        id={"#{@prefix}-to-errors"}
        role="alert"
        class="space-y-1 text-xs font-medium text-red-700 dark:text-red-300"
      >
        <li :for={message <- @messages} class="flex items-start gap-1">
          <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
          {message}
        </li>
      </ul>
    </div>
    """
  end
end
