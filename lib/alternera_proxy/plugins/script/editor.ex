defmodule AlterneraProxy.Plugins.Script.Editor do
  @moduledoc """
  Editor for a Script step's settings (`AlterneraProxy.Plugins.Script`),
  mounted by the pipeline editor once per step: the language
  (always `lua`, shown as fixed text and kept in the settings) and the Lua
  source in a monospace textarea.

  The source reports as it is typed (`change`, debounced 500 ms) and is
  stored as typed. Each change is parsed with `Plugins.Script.init/1`, which
  only parses (it never runs the script), and a refusal is shown under the
  textarea with its line while there is no save error to show; the save's
  own refusal arrives in `errors` and is shown under the step.

  "Generate from" (`generate`, shown while the pipeline editor has an
  exchange to preview against) asks the pipeline editor
  (`Plugin.Editor.request_step_input/3`) to put the starter script
  of the body picked beside it (`generate_source`: the step's input, or
  the exchange's request or response body as recorded) in the source;
  for the step's input: a script that returns the body this
  step gets (the exchange's body on its side as the earlier steps leave
  it) unchanged: for JSON one that decodes it, rebuilds it from its key
  names and encodes it again, and `return req.body` / `return res.body`
  otherwise
  (`Plugins.Script.Starter`). It asks first (`data-confirm`)
  when the source is neither empty nor that starter. When there is no
  input body the pipeline editor sends back a `generate_note`, shown under
  the button until the source changes.

  The help above the controls (collapsed under a **Help** toggle,
  `Plugin.Editor.disclosure/1`, its state remembered per browser)
  names what the script reads (`req`, `res`, `vars`), what it must return
  for its target (and the second value that sets the content type), and
  the JSON and XML helpers.

  **To** (`to_section/1`, reported through `targets`, `add_result`,
  `add_named` and `remove_target`, its inputs named as `TargetList`'s so
  that `TargetList.changed/5` reads them) is in two parts. **Returned
  value** is the one place the value the script returns goes (a whole
  body, never a path in one), or none: **Don't write it** removes its row
  and **Write it** brings it back. **Named values** lists the names the
  source sets in its `outputs` table (`Script.Reads.output_names/1`, as
  it is typed), which the steps after it read without any row, and one
  row per **Copy a value to a variable**, offered a variable, an outer
  pipeline parameter, context or the response status; a row stored with
  another place keeps it and is marked as writing into the message. The
  rows are checked as they change (`check/1`), so two that write one place
  are flagged at once, in the section's words. A step with neither
  `target` nor `targets` shows one Result row to the side's whole body,
  as the plugin reads it. The list is stored in the shape the step had
  before when it fits: nothing for that one default row, `"target"` for
  one Result row elsewhere, and `"targets"` otherwise, the Result row
  explicit (a list of Output rows only discards the returned value, so
  removing the Result row next to an Output row does that). Removing the
  last row stores an empty `"targets"`: the step writes nothing and only
  keeps what it returns and sets in `outputs`, for the steps after it
  (`steps.<id>.body`, `steps.<id>.outputs.<name>`), and the list shows
  that under **To**; **Add target** on it brings back the default Result
  row (stored as nothing again). Under the code, **Reads** says what the step
  reads of the exchange (`Plugins.Script.Reads`), and so which bodies it
  holds. The side it works on is its section's (the pipeline editor hands
  it in `settings["direction"]`); there is no direction field. Under a
  record script, **How the body goes through the script** lists the parts
  of the body in order (`flow/1`), each with the function that gets it
  decoded and whose result is encoded in its place, or "left out":
  the JSON a record script never decodes or encodes itself. For a
  Stream script, the flow names the array its `stream { from = …, as = … }`
  line points at (`Script.Reads.stream/1`), and warns when the step's
  exchange has no array there.

  The source is edited in a code editor (the `LuaEditor` hook,
  `assets/js/hooks/lua_editor.js`, CodeMirror in the separate
  `lua_editor.js` bundle): Lua colouring, completion of the globals, the
  helper tables and the step input's JSON fields (`data-fields`, the
  `json_paths` of the step's side: key names and array positions, never
  values), and a marker on the line the check or the save names
  (`data-error-line`, `data-error-message`). The textarea stays the form's
  field; the editor hides it and writes every edit into it, so the
  `change` event, its debounce and the copy button read it as before.
  A source the pipeline editor replaces reaches the editor as the
  `"lua_editor:set"` event. Without JavaScript, or until the bundle has
  loaded, the textarea is shown and used as it is.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings` (with the section's side in `direction`), `errors`,
  `tenant_id`, `read_only`, `step_input?`, `json_paths`, `starter` (the
  source last generated for the step, or nil) and `notify` (it ignores the others the
  pipeline editor passes every step editor). The new settings go to the pipeline
  editor with `Plugin.Editor.notify_step_settings_changed/2` as
  `%{"direction" => …, "language" => "lua", "source" => …}`, with
  `"target"` or `"targets"` as the To list says and `"mode"`. A read-only
  editor refuses every event, Generate included, as the other step editors
  do (the pipeline editor's fieldset disables its buttons).
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugins.Script
  alias AlterneraProxy.Plugins.Script.Reads
  alias AlterneraProxy.Plugins.Script.Starter

  @impl true
  def update(assigns, socket) do
    # A source the pipeline editor replaced (a starter) is not the one the
    # check was made for.
    replaced? =
      Map.has_key?(assigns, :settings) and Map.has_key?(socket.assigns, :settings) and
        source_of(assigns.settings) != source_of(socket.assigns.settings)

    socket =
      socket
      |> assign(assigns)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:step_input?, fn -> false end)
      |> assign_new(:starter, fn -> nil end)
      |> assign_new(:generate_note, fn -> nil end)
      |> assign_new(:generate_source, fn -> :step_input end)
      |> assign_new(:check, fn -> nil end)
      |> assign_new(:json_paths, fn -> %{} end)
      |> assign_new(:name_hints, fn -> %{} end)
      |> assign_new(:step_id, fn -> nil end)
      |> then(&if(replaced?, do: assign(&1, check: nil, generate_note: nil), else: &1))
      |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])
      |> assign_new(:editor_src, fn ->
        Phoenix.VerifiedRoutes.static_path(socket, "/assets/js/lua_editor.js")
      end)

    # The code editor over the textarea takes a replaced source from this
    # event, whatever it holds (see assets/js/hooks/lua_editor.js).
    if replaced? do
      {:ok,
       push_event(socket, "lua_editor:set", %{
         id: "#{socket.assigns.prefix}-source",
         source: source_of(socket.assigns.settings)
       })}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ScriptEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # A field's change. The payload carries the whole pipeline form;
  # `_target` names the input that changed.
  def handle_event("change", params, socket) do
    prefix = socket.assigns.prefix

    with {:ok, field} <- changed_input(params, prefix),
         value when is_binary(value) <- Map.get(params, "#{prefix}-#{field}") do
      typed(socket, field, value)
    else
      _ ->
        Logger.warning("ScriptEditor ignored a field change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  # The To list's events; a Stream script's list is fixed to its body
  # (grayed out), so they are refused there.
  def handle_event(event, params, socket)
      when event in ~w(targets add_target add_result add_named remove_target) do
    if mode_of(settings(socket.assigns.settings)) == "stream" do
      Logger.warning(
        "ScriptEditor #{event} refused: a Stream script writes its body (#{inspect(Map.keys(params))})"
      )

      {:noreply, socket}
    else
      target_event(event, params, socket)
    end
  end

  def handle_event("generate", _params, socket) do
    mode = socket.assigns.settings |> settings() |> mode_of() |> String.to_existing_atom()
    request_step_input(socket.assigns, mode, socket.assigns.generate_source)
    {:noreply, socket}
  end

  # What Generate builds from: the step's input, or the exchange's request
  # or response body as recorded. The editor's own state, not a setting.
  def handle_event("set_generate_source", %{"generate_source" => source}, socket)
      when source in ["step_input", "request", "response"] do
    {:noreply,
     assign(socket, generate_source: String.to_existing_atom(source), generate_note: nil)}
  end

  # Stream or Full body. A source that already fits the mode stays; one
  # that does not is replaced by the mode's starter: the step input's when
  # there is one (the pipeline editor writes it), the mode's template
  # otherwise. The button asks first when that replaces an edited source.
  def handle_event("set_mode", %{"mode" => mode}, socket) when mode in ["stream", "full_body"] do
    settings = socket.assigns.settings |> settings() |> Map.put("mode", mode)

    # A stream writes the body it streams: its To list goes back to that.
    settings = if mode == "stream", do: Map.drop(settings, ["target", "targets"]), else: settings

    cond do
      fits?(settings["source"], mode) ->
        socket |> assign(check: check(settings)) |> put_settings(settings)

      # The check is for the settings as they now stand: a starter that
      # arrives replaces the source, and `update/2` clears it then; when none
      # does, the mismatch stays in view.
      socket.assigns.step_input? ->
        {:noreply, socket} = socket |> assign(check: check(settings)) |> put_settings(settings)
        request_step_input(socket.assigns, String.to_existing_atom(mode))
        {:noreply, socket}

      true ->
        source = Starter.template(side_atom(settings["direction"]), String.to_existing_atom(mode))

        settings =
          Map.put(settings, "source", source)

        socket |> assign(check: nil, generate_note: nil) |> put_settings(settings)
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ScriptEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # A To row's output, key or location (`TargetList`).
  defp target_event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    side = settings["direction"]

    case TargetList.changed(params, prefix, rows(settings), side, Script.outputs()) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("ScriptEditor ignored a To row change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  defp target_event("add_target", _params, socket) do
    settings = settings(socket.assigns.settings)

    # From an empty list, the first row is the default Result row: the step
    # writes its body again.
    rows =
      case rows(settings) do
        [] -> [default_row(settings["direction"])]
        rows -> TargetList.add(rows, Script.outputs(), key_suggestions(settings))
      end

    put_settings(socket, put_rows(settings, rows))
  end

  # The returned value written again: its row, to the side's whole body,
  # first in the list.
  defp target_event("add_result", _params, socket) do
    settings = settings(socket.assigns.settings)
    rows = rows(settings)

    if Enum.any?(rows, &result_row?/1),
      do: {:noreply, socket},
      else: put_settings(socket, put_rows(settings, [default_row(settings["direction"]) | rows]))
  end

  # A named value copied to a variable: an `outputs` row, starting with a
  # name the script sets that no row copies yet.
  defp target_event("add_named", _params, socket) do
    settings = settings(socket.assigns.settings)
    named = Enum.filter(Script.outputs(), &(&1.name == "outputs"))
    rows = TargetList.add(rows(settings), named, key_suggestions(settings))
    put_settings(socket, put_rows(settings, rows))
  end

  defp target_event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("ScriptEditor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  defp target_event(event, params, socket) do
    Logger.warning("ScriptEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # The input a change event is about: `_target`, or, without one, the only
  # input of this step among the params.
  defp changed_input(%{"_target" => [name]} = params, prefix) when is_map_key(params, name),
    do: field_of(name, prefix)

  defp changed_input(params, prefix) do
    case params
         |> Map.keys()
         |> Enum.map(&field_of(&1, prefix))
         |> Enum.filter(&match?({:ok, _}, &1)) do
      [field] -> field
      _ -> :error
    end
  end

  defp field_of(name, prefix) when is_binary(name) do
    case String.split(name, prefix <> "-", parts: 2) do
      ["", field] when field in ~w(source) -> {:ok, field}
      _ -> :error
    end
  end

  defp field_of(_name, _prefix), do: :error

  defp typed(socket, field, value) do
    settings = put_field(settings(socket.assigns.settings), field, value)
    socket |> assign(check: check(settings), generate_note: nil) |> put_settings(settings)
  end

  # What the plugin refuses in the settings as they stand, nil for none.
  defp check(settings) do
    case Script.init(settings) do
      {:ok, _opts} ->
        nil

      {:error, messages} ->
        Logger.warning(
          "ScriptEditor: the settings as edited are refused: #{Enum.join(messages, "; ")}"
        )

        messages
    end
  end

  # A Stream script's parts of the body, in order, each with the function
  # that gets it (nil: those keys are left out), from its `stream` line.
  defp flow(source) do
    case Reads.stream(source) do
      {:ok, %{from: from, as: as}} when is_binary(from) and from not in ["$", ""] ->
        path = "$." <> Enum.join(Script.Settings.records_path(from), ".")
        hooks = Reads.defines(source, ["head", "tail"])

        sent =
          if as == "$",
            do: "sent alone",
            else: "sent as #{as || List.last(String.split(path, "."))}"

        [
          %{
            id: "head",
            part: "The keys before #{path}",
            function: "head" in hooks && "head()",
            drop?: as == "$",
            without: "left out (no head)"
          },
          %{
            id: "each",
            part: "Each element of #{path}, #{sent}",
            function: "each()",
            drop?: false,
            without: nil
          },
          %{
            id: "tail",
            part: "The keys after #{path}",
            function: "tail" in hooks && "tail()",
            drop?: as == "$",
            without: "left out (no tail)"
          }
        ]

      _root ->
        [
          %{
            id: "each",
            part: "Each element of the body's JSON array (or child of an XML root)",
            function: "each()",
            drop?: false,
            without: nil
          }
        ]
    end
  end

  # The `stream` line's array, when the step's exchange has JSON on this
  # side and no array at that path: a typo shows before it meets traffic.
  # Only for a step that sees the body as recorded (`input_as_recorded?`,
  # no body step before it): after one, the recorded paths are not its
  # input's.
  defp missing_array(settings, source, json_paths) do
    with {:ok, %{from: from}} when is_binary(from) <- Reads.stream(source),
         keys when keys != [] <- Script.Settings.records_path(from),
         [_ | _] = paths <- Map.get(json_paths || %{}, side_atom(settings["direction"]), []),
         path = "$." <> Enum.join(keys, "."),
         false <- path in paths do
      path
    else
      _found_or_unknown -> nil
    end
  end

  defp put_field(settings, "source", value), do: Map.put(settings, "source", value)

  # The mode as set, or the source's: Stream when it defines `each`.
  defp mode_of(%{"mode" => mode}), do: mode

  defp mode_of(settings),
    do: if(Reads.each?(settings["source"] || ""), do: "stream", else: "full_body")

  # Whether a source fits a mode: an empty one fits either.
  defp fits?(source, mode) do
    String.trim(source || "") == "" or Reads.each?(source) == (mode == "stream")
  end

  defp side_atom("response"), do: :response
  defp side_atom(_request), do: :request

  # Switching to `mode` replaces the source when it does not fit; asked
  # first when the source is the user's own (not empty, not the starter).
  defp mode_confirm(source, starter, mode) do
    if not fits?(source, mode) and source != starter,
      do: "Switching to #{mode_label(mode)} replaces your script with a generated one. Continue?"
  end

  defp mode_label("stream"), do: "Stream"
  defp mode_label("full_body"), do: "Full body"

  # The pipeline editor hears of a change only when the settings changed.
  defp put_settings(socket, settings) do
    if settings == socket.assigns.settings do
      {:noreply, socket}
    else
      notify_step_settings_changed(socket.assigns, settings)
      {:noreply, socket |> assign(:settings, settings) |> recheck_targets(settings)}
    end
  end

  # A change to the To rows is checked at once, as the source is while it
  # is typed: two rows writing one place show as they are picked, not when
  # the save refuses them. A source still being typed keeps its own check.
  defp recheck_targets(socket, settings) do
    if Map.take(settings, ["target", "targets"]) ==
         Map.take(settings(socket.assigns[:checked_targets] || %{}), ["target", "targets"]) and
         socket.assigns[:checked_targets] != nil do
      socket
    else
      socket
      |> assign(:checked_targets, settings)
      |> assign(:check, check(settings))
    end
  end

  # Only the keys the plugin reads, string keys, the language always lua;
  # the target or the To list when there is one.
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    base = %{
      "direction" => Map.get(settings, "direction", "request"),
      "language" => "lua",
      "source" => Map.get(settings, "source", "")
    }

    base =
      case settings do
        %{"mode" => mode} when mode in ["stream", "full_body"] -> Map.put(base, "mode", mode)
        _derived -> base
      end

    case settings do
      %{"targets" => rows} when is_list(rows) -> Map.put(base, "targets", rows)
      %{"target" => %{} = target} -> Map.put(base, "target", target)
      _none -> base
    end
  end

  defp settings(_settings), do: settings(%{})

  # The To rows: the stored ones (a legacy `target` as one Result row), an
  # explicit empty list as none (the step keeps only), or, without either
  # key, the one Result row the plugin writes by default.
  defp rows(%{"targets" => []}), do: []

  defp rows(settings) do
    case TargetList.rows(settings, Script.outputs()) do
      [] -> [default_row(settings["direction"])]
      rows -> rows
    end
  end

  defp default_row(side),
    do: %{"output" => "body", "to" => %{"in" => LocationPicker.default_body("target", side)}}

  # The rows stored in the shape the step had before when they fit one:
  # nothing for the default Result row, a single `target` for one Result
  # row elsewhere, the list otherwise. No row at all is an explicit empty
  # list, which the plugin reads as "write nothing": the step only keeps
  # what it returned and set in `outputs`, for the steps after it.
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

  # The names an Output row's key is suggested from: those the source
  # assigns in its `outputs` table.
  defp key_suggestions(settings), do: %{"outputs" => Reads.output_names(settings["source"])}

  defp source_of(settings), do: settings(settings)["source"]

  defp result_row?(row), do: row["output"] == "body"

  # A named value's row offers the places a value is handed on through: a
  # variable, an outer pipeline parameter, context, and the response status
  # where the response is written. A row stored with another place (a body,
  # a header) keeps it, shown and marked: it writes into the message, which
  # is the returned value's job.
  @handed_on ["vars", "outer", "context", "response_status"]

  defp named_kinds(row, side, outputs) do
    all = TargetList.kinds(row, side, outputs)
    current = get_in(row, ["to", "in"])
    Enum.filter(all, fn {kind, _label} -> kind in @handed_on or kind == current end)
  end

  defp handed_on?(row), do: get_in(row, ["to", "in"]) in [nil | @handed_on]

  # The messages about the To rows, said in the section's words: "To row 2
  # (outputs · id): writes where row 1 writes" becomes "Named value id:
  # writes where the returned value writes".
  # Only the To list's own messages (`Plugin.Targets`): a row's, the
  # single target's (`Script target: `), or one about the quoted
  # `"targets"` / `"target"` keys. A message that merely
  # says the word target stays with the script's.
  @to_message ~r/^(?:Script target: |(?:Script: )?(?:To row \d+|.*"targets?"))/

  defp to_message?(message), do: Regex.match?(@to_message, to_string(message))

  # A row's own messages (`To row N (…): …`) go to its picker, which marks
  # its fields and says why under them (`LocationPicker.picker/1`'s
  # `error`), by the row's place from 0; the first one per row. The rest
  # stay under the section.
  @row_message ~r/^(?:Script: )?To row (\d+)(?: \([^)]*\))?: (.*)$/s

  defp row_errors(messages, rows) do
    Enum.reduce(messages, {%{}, []}, fn message, {by_row, rest} ->
      case Regex.run(@row_message, to_string(message)) do
        [_all, index, text] when byte_size(index) < 6 and index != "0" ->
          at = String.to_integer(index) - 1

          if at < length(rows),
            do: {Map.put_new(by_row, at, capitalize(to_words(text, rows))), rest},
            else: {by_row, rest ++ [message]}

        _other ->
          {by_row, rest ++ [message]}
      end
    end)
  end

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp capitalize(text), do: text

  defp to_words(message, rows) do
    message
    |> to_string()
    |> String.replace_prefix("Script: ", "")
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

  # The JSON paths of the step's side of the preview exchange (`$.a.0.b`,
  # key names and array positions, never values), for the code editor's
  # field completions after `input.`; nil without any.
  defp fields_json(json_paths, direction) do
    case Map.get(json_paths || %{}, side_atom(direction), []) do
      [] -> nil
      paths -> Jason.encode!(paths)
    end
  end

  # The line and message the code editor marks: the first message naming a
  # line (`line 3: syntax error before: end`), from the save's refusal when
  # there is one, else from the check of the source as typed. Luerl counts
  # lines from the script's first line, as the editor does.
  defp error_marker(check, errors) do
    messages = if errors != [], do: errors, else: check || []

    Enum.find_value(messages, {nil, nil}, fn message ->
      case Regex.run(~r/line (\d+): (.*)/s, to_string(message)) do
        [_all, line, text] -> {line, text}
        nil -> nil
      end
    end)
  end

  # Generating over a source that is neither empty nor the starter itself
  # asks first.
  defp generate_confirm(source, starter) do
    if String.trim(source) != "" and source != starter,
      do: "Replace the script with one built from this step's input body?"
  end

  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-sm"

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)
    # Parsed once for what the render reads of the source.
    parsed = Reads.parsed(settings["source"] || "")
    each? = Reads.each?(parsed)

    {error_line, error_message} = error_marker(assigns.check, assigns.errors)
    rows = rows(settings)
    messages = if assigns.errors != [], do: assigns.errors, else: assigns.check || []
    {to_messages, source_messages} = Enum.split_with(messages, &to_message?/1)
    {row_errors, to_messages} = row_errors(to_messages, rows)

    assigns =
      assign(assigns,
        direction: settings["direction"],
        source: settings["source"],
        input_class: @input_class,
        select_class: @select_class,
        rows: rows,
        result_at: Enum.find_index(rows, &result_row?/1),
        named: for({row, at} <- Enum.with_index(rows), not result_row?(row), do: {row, at}),
        output_names: Reads.output_names(settings["source"]),
        to_messages: Enum.map(to_messages, &to_words(&1, rows)),
        row_errors: row_errors,
        step_messages: messages,
        source_messages: source_messages,
        outputs: Script.outputs(),
        key_suggestions: key_suggestions(settings),
        max_kib: div(Script.Settings.max_source_bytes(), 1024),
        fields_json: fields_json(assigns.json_paths, settings["direction"]),
        settings: settings,
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        reads: Reads.analyse(parsed),
        each?: each?,
        mode: settings["mode"] || if(each?, do: "stream", else: "full_body"),
        flow: flow(parsed),
        missing_array:
          Map.get(assigns, :input_as_recorded?, false) &&
            missing_array(settings, parsed, assigns.json_paths),
        error_line: error_line,
        error_message: error_message
      )

    ~H"""
    <div id={@id} data-step-editor="script" class="space-y-2">
      <.disclosure
        id={"#{@prefix}-help-section"}
        label="Help"
        remember="pipelineEditor.help.script"
      >
        <div id={"#{@prefix}-help"} class="text-xs text-gray-500 dark:text-gray-300 space-y-1">
          <p>
            The script reads <code class="font-mono">req</code>, the request, and on the response <code class="font-mono">res</code>, the response: each has
            <code class="font-mono">headers</code>
            (lower-case names), <code class="font-mono">body</code>
            (a string, or nil when it is not held) and <code class="font-mono">content_type</code>;
            <code class="font-mono">req.query</code>
            has the query parameters. <code class="font-mono">vars</code>
            holds this pipeline's variables.
          </p>
          <p>
            What it returns goes where <strong>Returned value</strong>
            says, usually the whole body: a string for a body, a header or a query parameter, any JSON value for a variable. Nothing (or nil) leaves it unchanged; anything else fails the step.
          </p>
          <p>
            To hand facts to the steps after it without touching the message, it sets
            <strong>named values</strong>
            in its <code class="font-mono">outputs</code>
            table (<code class="font-mono">outputs.order_id = 42</code>). Later steps read them as <code class="font-mono">steps.&lt;id&gt;.outputs.order_id</code>;
            <strong>Copy a value to a variable</strong>
            also puts one in a variable.
          </p>
          <p>
            For JSON, decode with <code class="font-mono">json.decode(req.body)</code>
            and return <code class="font-mono">json.encode(...)</code>. For a body, a second return value sets the Content-Type header: <code class="font-mono">return json.encode(rows), "application/json"</code>; without one it stays as it was. For any other target it is ignored.
          </p>
          <p>
            For XML, <code class="font-mono">xml.decode(res.body)</code>
            gives an element tree (<code class="font-mono">name</code>, <code class="font-mono">attrs</code>, <code class="font-mono">children</code>) and
            <code class="font-mono">xml.encode(tree)</code>
            writes it back; <code class="font-mono">xml.find</code>, <code class="font-mono">xml.findall</code>, <code class="font-mono">xml.text</code>, <code class="font-mono">xml.attr</code>,
            <code class="font-mono">xml.element</code>
            and <code class="font-mono">xml.totable</code>
            (for JSON) work on it.
          </p>
        </div>
      </.disclosure>

      <div id={"#{@prefix}-code"} class="group/code">
        <.section_toggle id={"#{@prefix}-code"}>Configuration</.section_toggle>
        <div id={"#{@prefix}-code-content"} class="mt-2 space-y-4 group-data-[collapsed]/code:hidden">
          <div id={"#{@prefix}-mode"} role="radiogroup" aria-label="Mode" class="space-y-1">
            <div class="alternera-segmented">
              <button
                :for={{mode, label} <- [{"full_body", "Full body"}, {"stream", "Stream"}]}
                type="button"
                id={"#{@prefix}-mode-#{mode}"}
                role="radio"
                aria-checked={to_string(@mode == mode)}
                phx-click="set_mode"
                phx-value-mode={mode}
                phx-target={@myself}
                data-confirm={@mode != mode && mode_confirm(@source, @starter, mode)}
                class="alternera-segment px-3"
              >
                {label}
              </button>
            </div>
            <p id={"#{@prefix}-mode-note"} class="text-xs text-gray-600 dark:text-gray-300">
              <%= if @mode == "full_body" do %>
                <span class="font-medium">Holds the body:</span>
                the whole body is read first, up to the tenant's limit, and the script runs once on <span class="font-mono">{if @direction == "response", do: "res", else: "req"}.body</span>.
              <% else %>
                <span class="font-medium">Streams:</span>
                the body is never held whole. The script's <span class="font-mono">each(item)</span>
                is called for every element of an array as it arrives.
              <% end %>
            </p>
          </div>
          <div class="flex flex-wrap items-center gap-3">
            <span id={"#{@prefix}-language"} class="text-xs text-gray-600 dark:text-gray-300">
              Language: <span class="font-mono">Lua</span>
            </span>
            <%!-- Generate, and the body it builds from: the step's input, or
                 the exchange's body as recorded on either side. --%>
            <span :if={@step_input?} class="inline-flex items-center gap-1.5">
              <button
                type="button"
                id={"#{@prefix}-generate"}
                phx-click="generate"
                phx-target={@myself}
                data-confirm={generate_confirm(@source, @starter)}
                title="Build a script that returns that body unchanged, as a sample of what this step reads"
                class="alternera-btn alternera-btn-outline alternera-btn-xs"
              >
                Generate from
              </button>
              <select
                id={"#{@prefix}-generate-source"}
                name="generate_source"
                phx-change="set_generate_source"
                phx-target={@myself}
                aria-label="The body to generate the script from"
                class="alternera-input-xs"
              >
                <option value="step_input" selected={@generate_source == :step_input}>
                  step input
                </option>
                <option value="request" selected={@generate_source == :request}>
                  recorded request body
                </option>
                <option value="response" selected={@generate_source == :response}>
                  recorded response body
                </option>
              </select>
            </span>
          </div>
          <p
            :if={@generate_note}
            id={"#{@prefix}-generate-note"}
            class="text-xs text-amber-700 dark:text-amber-300"
          >
            {@generate_note}
          </p>

          <%!-- A Stream script writes the body it streams, nothing else: the
            To list shows that, grayed out and not editable. --%>
          <fieldset
            id={"#{@prefix}-targets"}
            disabled={@mode == "stream"}
            class={@mode == "stream" && "opacity-50 pointer-events-none"}
          >
            <.to_section
              prefix={@prefix}
              rows={@rows}
              result_at={@result_at}
              named={@named}
              output_names={@output_names}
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
          </fieldset>
          <p
            :if={@mode == "stream"}
            id={"#{@prefix}-targets-note"}
            class="-mt-2 text-xs text-gray-500 dark:text-gray-300"
          >
            A stream always writes the body it streams.
          </p>

          <div>
            <div class="flex items-center justify-between mb-1">
              <label
                id={"#{@prefix}-source-label"}
                for={"#{@prefix}-source"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Source (at most {@max_kib} KiB)
              </label>
              <%!-- Copies the source as it stands in the field, typed but not
                yet sent included (`CopyContent` reads a field's value). --%>
              <.copy_button
                id={"#{@prefix}-source-copy"}
                selector={"##{@prefix}-source"}
                title="Copy the script"
              />
            </div>
            <%!-- The code editor (LuaEditor, CodeMirror) draws into this element
              and hides the textarea, which stays the form's field: the hook
              writes every edit into it. Its data-* attributes reach the
              editor on each patch; data-fields carries JSON key paths only. --%>
            <%!-- Resizable by its bottom edge (`alternera-code-resize`); the height
              dragged to stays, as the element is the browser's. --%>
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
              data-editor-parent={"#{@prefix}-source-cm"}
              data-editor-src={@editor_src}
              data-labelled-by={"#{@prefix}-source-label"}
              data-read-only={to_string(@read_only)}
              data-fields={@fields_json}
              data-error-line={@error_line}
              data-error-message={@error_message}
              rows="12"
              spellcheck="false"
              autocomplete="off"
              class={[@input_class, "font-mono text-xs leading-5"]}
            >{@source}</textarea>
            <ul
              :if={@errors == [] and @source_messages != []}
              id={"#{@prefix}-check"}
              class="mt-1 text-xs text-red-600 dark:text-red-400 space-y-1"
            >
              <li :for={message <- @source_messages}>{message}</li>
            </ul>
            <p
              :if={@source != ""}
              id={"#{@prefix}-reads"}
              class="mt-1 text-xs text-gray-500 dark:text-gray-300"
              title="Found in the script before it runs: the bodies it reads are the ones held for it"
            >
              Reads: <span class="font-mono">{Reads.describe(@reads)}</span>
            </p>
            <%!-- How the body goes through a record script: the proxy decodes
              each part, calls the script's function on it and encodes what it
              returns, none of which the script itself shows. --%>
            <div
              :if={@mode == "stream" and @each?}
              id={"#{@prefix}-records"}
              class="mt-2 text-xs text-gray-600 dark:text-gray-300"
              title="The script defines each(record): the proxy calls it per element and streams the array"
            >
              <p class="font-medium text-gray-700 dark:text-gray-200">
                How the body goes through the script
              </p>
              <ul class="mt-1 space-y-0.5">
                <li
                  :for={row <- @flow}
                  id={"#{@prefix}-flow-#{row.id}"}
                  class="flex flex-wrap items-center gap-x-1.5"
                >
                  <span>{row.part}</span>
                  <%= if row.drop? do %>
                    <span class="text-gray-400 dark:text-gray-500">→</span>
                    <span>dropped</span>
                  <% end %>
                  <%= if row.function && not row.drop? do %>
                    <span class="text-gray-400 dark:text-gray-500">→ decoded →</span>
                    <span class="px-1 font-mono rounded bg-gray-100 text-gray-800 dark:bg-gray-800 dark:text-gray-100">
                      {row.function}
                    </span>
                    <span class="text-gray-400 dark:text-gray-500">→ encoded →</span>
                    <span>sent in its place</span>
                  <% end %>
                  <%= if !row.function && not row.drop? do %>
                    <span class="text-gray-400 dark:text-gray-500">→</span>
                    <span>{row.without}</span>
                  <% end %>
                </li>
              </ul>
              <p
                :if={@missing_array}
                id={"#{@prefix}-missing-array"}
                class="mt-1 text-amber-700 dark:text-amber-300"
              >
                The step's exchange has no array at <span class="font-mono">{@missing_array}</span>: check
                <span class="font-mono">from</span>
                in the <span class="font-mono">stream</span>
                line.
              </p>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # **To**, in two parts. The returned value: one place, or none (then
  # later steps read it as `steps.<id>.body`). The named values the script
  # sets in `outputs`: handed to later steps as they are
  # (`steps.<id>.outputs.<name>`), and copied to a variable by a row of
  # their own. Every input keeps the To list's names
  # (`<prefix>-to-<row>-…`, rows counted in the stored list), so
  # `TargetList.changed/5` reads them as it reads the list's own rows.
  attr :prefix, :string, required: true
  attr :rows, :list, required: true
  attr :result_at, :any, required: true
  attr :named, :list, required: true
  attr :output_names, :list, required: true
  attr :messages, :list, required: true

  attr :row_errors, :map,
    default: %{},
    doc: "a row's save error by its place, shown at its picker"

  attr :step_errors, :list,
    default: [],
    doc: "the step's messages, for a picker to find its place in"

  attr :outputs, :list, required: true
  attr :direction, :string, required: true
  attr :hints, :map, required: true
  attr :input_class, :string, required: true
  attr :step_id, :any, default: nil, doc: "the step's id, for the names later steps read"
  attr :myself, :any, required: true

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
            class="text-xs text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-white underline"
          >
            Don't write it
          </button>
        </div>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          What the script <code class="font-mono">return</code>s. For a body, a second string sets its Content-Type.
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
        <p
          :if={is_nil(@result_at)}
          id={"#{@prefix}-returned-none"}
          class="text-xs text-gray-700 dark:text-gray-200"
        >
          Not written: later steps can read it as <code class="font-mono">{@ref}.body</code>.
          <button
            type="button"
            id={"#{@prefix}-returned-on"}
            phx-click="add_result"
            phx-target={@myself}
            class="ml-1 text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300 underline"
          >
            Write it
          </button>
        </p>
      </div>

      <div id={"#{@prefix}-named"} class="space-y-1.5">
        <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">Named values</span>
        <p
          :if={@output_names == []}
          id={"#{@prefix}-named-help"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          None: set one with <code class="font-mono">outputs.&lt;name&gt; = …</code>
          to hand it to the steps after this one.
        </p>
        <p
          :if={@output_names != []}
          id={"#{@prefix}-named-help"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          Set by the script and handed to the steps after it, which read:
        </p>
        <ul
          :if={@output_names != []}
          id={"#{@prefix}-named-list"}
          class="divide-y divide-gray-200 dark:divide-gray-700 rounded border border-gray-200 dark:border-gray-700"
        >
          <li
            :for={name <- @output_names}
            id={"#{@prefix}-named-#{name}"}
            class="flex items-center justify-between gap-2 px-2 py-1 text-xs"
          >
            <code class="font-mono text-gray-900 dark:text-gray-100">{name}</code>
            <code class="font-mono truncate text-gray-500 dark:text-gray-300">{"#{@ref}.outputs.#{name}"}</code>
          </li>
        </ul>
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
              suggestions={@output_names}
              placeholder="name (empty: all, as one object)"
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
