defmodule Alternera.Plugins.Script.Editor do
  @moduledoc """
  Editor for a Script step's settings (`Alternera.Plugins.Script`),
  mounted by the pipeline editor once per step: the language
  (always `lua`, shown as fixed text and kept in the settings) and the Lua
  source in a monospace textarea.

  The source reports as it is typed (`change`, debounced 500 ms) and is
  stored as typed. Each change is checked as the save checks it
  (`Alternera.Plugin.Settings.errors/2`, which only parses the script, never
  runs it), and a refusal is shown under the textarea with its line while
  there is no save error to show; the save's own refusal arrives in
  `errors` (and by key in `setting_errors`) and is shown under the step.
  Each error shows by its key: a To row's at its row, a declared named
  value's at its entry, the rest under the source.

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
  it is typed), which the steps after it read without any row, with
  **Declare these** (`fill_declared`); once declared (the `"outputs"`
  setting, `Script.DeclaredOutputs`) it is the declared list instead,
  each entry's name, type and description editable (`declared`), with
  **Declare a named value** (`add_declared`), a trash button
  (`remove_declared`; the last one gone, the setting goes), **Fill from
  the script** for the names the source assigns that the list lacks, and
  a note on an entry the source assigns nowhere; a refused entry's
  message stands under it, checked as it is typed. Then one
  row per **Copy a value to a variable** (always offered: a script may set
  a name its text does not show), its name suggested from the
  declared names (the assigned ones without a declaration), offered a variable, an outer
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

  **Memory limit** and **Starting heap** (`advanced/1`) are the settings
  drawn outside this component: the pipeline editor puts them in the step card's **Advanced**
  section, beside On failure and Timeout (the proxy's `Editor.StepBodies`,
  which asks an editor for `advanced/1` and the setting keys it shows,
  `advanced_keys/0`). Its events come here (`phx-target` names this
  component), so a change is laid over the settings as they stand.
  **Automatic**, **Flat** or **Body ×** (`set_memory_mode`), then the
  number (`memory_value`), stored as `memory_limit` (`Script.MemoryLimit`):
  no setting under Automatic, and the text as typed when it is no whole
  number, so the save refuses it by name. Body × is off in Stream mode,
  which holds no body, and switching to Stream takes it back to
  Automatic. Under it is **Starting heap** (`starting_heap_value`), a
  number of KiB stored as `starting_heap_kib` (`Script.StartingHeap`),
  no setting while it is empty. Each one's refusals show under it alone.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings` (with the section's side in `direction`), `errors`,
  `setting_errors`, `tenant_id`, `read_only`, `step_input?`, `json_paths`,
  `starter` (the source last generated for the step, or nil) and `notify`
  (it ignores the others the pipeline editor passes every step editor). It
  is on the editor base (`use Alternera.Plugin.Editor`). The new settings
  go to the pipeline editor with the base's `put_settings/2` as
  `%{"direction" => …, "language" => "lua", "source" => …}`, with
  `"target"` or `"targets"` as the To list says and `"mode"`. A read-only
  editor refuses every event, Generate included (the base does, and the
  pipeline editor's fieldset disables its buttons).
  """
  use Alternera.Plugin.Editor

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Plugin.Editor.LocationPicker
  alias Alternera.Plugin.Editor.RowErrors
  alias Alternera.Plugin.Editor.TargetList
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.Script
  alias Alternera.Plugins.Script.DeclaredOutputs
  alias Alternera.Plugins.Script.MemoryLimit
  alias Alternera.Plugins.Script.Reads
  alias Alternera.Plugins.Script.Starter
  alias Alternera.Plugins.Script.StartingHeap
  alias Phoenix.LiveView.JS

  @impl true
  def update(assigns, socket) do
    # A source the pipeline editor replaced (a starter) is not the one the
    # check was made for.
    replaced? =
      Map.has_key?(assigns, :settings) and Map.has_key?(socket.assigns, :settings) and
        source_of(assigns.settings) != source_of(socket.assigns.settings)

    socket =
      socket
      |> update_props(assigns)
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
      |> assign_new(:format_worker_src, fn ->
        Phoenix.VerifiedRoutes.static_path(socket, "/assets/js/lua_format_worker.js")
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

  # The declared named values (`Script.DeclaredOutputs`): one field of an
  # entry changed, an entry added or removed, and the names the source
  # assigns that the list lacks added to it.
  def handle_event("declared", params, socket) do
    prefix = socket.assigns.prefix
    settings = settings(socket.assigns.settings)
    list = declared_list(settings)

    with [name] <- Map.get(params, "_target"),
         [_all, index, field] <-
           Regex.run(~r/^#{Regex.escape(prefix)}-declared-(\d+)-(name|type|description)$/, name),
         {at, ""} <- Integer.parse(index),
         %{} = entry <- Enum.at(list, at),
         value when is_binary(value) <- Map.get(params, name) do
      report(
        socket,
        Map.put(settings, "outputs", List.replace_at(list, at, Map.put(entry, field, value)))
      )
    else
      _other ->
        Logger.warning(
          "ScriptEditor ignored a declared output change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  # The script assigns one name in place of one declared: the declaration
  # follows it, and the pipeline editor takes the readers along as for a
  # rename typed in the list.
  def handle_event("rename_declared", %{"from" => old, "to" => new}, socket) do
    settings = settings(socket.assigns.settings)

    if DeclaredOutputs.suggested_rename(settings) == {old, new} do
      report(socket, DeclaredOutputs.rename(settings, old, new))
    else
      Logger.warning("ScriptEditor ignored rename_declared #{inspect(old)} to #{inspect(new)}")
      {:noreply, socket}
    end
  end

  def handle_event("add_declared", _params, socket) do
    settings = settings(socket.assigns.settings)
    list = declared_list(settings)

    if length(list) >= DeclaredOutputs.max() do
      Logger.warning(
        "ScriptEditor add_declared refused: #{DeclaredOutputs.max()} declared already"
      )

      {:noreply, socket}
    else
      report(socket, Map.put(settings, "outputs", list ++ [DeclaredOutputs.new("")]))
    end
  end

  def handle_event("remove_declared", %{"index" => index}, socket) do
    settings = settings(socket.assigns.settings)
    list = declared_list(settings)

    case Integer.parse(to_string(index)) do
      {at, ""} when at >= 0 and at < length(list) ->
        report(socket, put_declared(settings, List.delete_at(list, at)))

      _other ->
        Logger.warning("ScriptEditor ignored remove_declared #{inspect(index)}")
        {:noreply, socket}
    end
  end

  # Declares what the source assigns and the list lacks; with nothing to
  # add and nothing declared, one empty entry to fill in.
  def handle_event("fill_declared", _params, socket) do
    settings = settings(socket.assigns.settings)
    list = declared_list(settings)

    case undeclared(settings) do
      [] when list == [] ->
        report(socket, Map.put(settings, "outputs", [DeclaredOutputs.new("")]))

      names ->
        added =
          names
          |> Enum.take(DeclaredOutputs.max() - length(list))
          |> Enum.map(&DeclaredOutputs.new/1)

        report(socket, Map.put(settings, "outputs", list ++ added))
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
    # Nothing of it is held, so a Body × limit has nothing to multiply.
    settings =
      if mode == "stream",
        do: settings |> Map.drop(["target", "targets"]) |> drop_body_limit(),
        else: settings

    cond do
      fits?(settings["source"], mode) ->
        socket |> assign(check: check(settings)) |> report(settings)

      # The check is for the settings as they now stand: a starter that
      # arrives replaces the source, and `update/2` clears it then; when none
      # does, the mismatch stays in view.
      socket.assigns.step_input? ->
        {:noreply, socket} = socket |> assign(check: check(settings)) |> report(settings)
        request_step_input(socket.assigns, String.to_existing_atom(mode))
        {:noreply, socket}

      true ->
        source = Starter.template(side_atom(settings["direction"]), String.to_existing_atom(mode))

        settings =
          Map.put(settings, "source", source)

        socket |> assign(check: nil, generate_note: nil) |> report(settings)
    end
  end

  # The Memory limit's mode (`advanced/1`).
  def handle_event("set_memory_mode", %{"mode" => mode}, socket)
      when mode in ["automatic", "flat", "body"] do
    settings = settings(socket.assigns.settings)

    case put_memory_mode(settings, mode) do
      {:ok, settings} ->
        report(socket, settings)

      {:error, reason} ->
        Logger.warning("ScriptEditor: set_memory_mode #{mode} refused: #{reason}")
        {:noreply, socket}
    end
  end

  # The number beside it, as typed.
  def handle_event("memory_value", params, socket) do
    prefix = socket.assigns.prefix

    with [name] <- Map.get(params, "_target"),
         {:ok, mode, field} <- memory_field(name, prefix),
         value when is_binary(value) <- Map.get(params, name) do
      limit = put_number(%{"mode" => mode}, field, value)
      report(socket, Map.put(settings(socket.assigns.settings), "memory_limit", limit))
    else
      _other ->
        Logger.warning(
          "ScriptEditor: ignored a memory limit change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  # The Starting heap, as typed; empty is the automatic one.
  def handle_event("starting_heap_value", params, socket) do
    case Map.get(params, "#{socket.assigns.prefix}-starting-heap") do
      value when is_binary(value) ->
        settings = settings(socket.assigns.settings)
        report(socket, put_number(settings, "starting_heap_kib", value))

      _none ->
        Logger.warning(
          "ScriptEditor: ignored a starting heap change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  # A To row's output, key or location (`TargetList`).
  defp target_event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    side = settings["direction"]

    case TargetList.changed(params, prefix, rows(settings), side, Script.outputs()) do
      {:ok, rows} ->
        report(socket, put_rows(settings, rows))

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

    report(socket, put_rows(settings, rows))
  end

  # The returned value written again: its row, to the side's whole body,
  # first in the list.
  defp target_event("add_result", _params, socket) do
    settings = settings(socket.assigns.settings)
    rows = rows(settings)

    if Enum.any?(rows, &result_row?/1),
      do: {:noreply, socket},
      else: report(socket, put_rows(settings, [default_row(settings["direction"]) | rows]))
  end

  # A named value copied to a variable: an `outputs` row with nothing
  # filled in, the name and the variable picked from their suggestions (an
  # empty name copies them all; the variable's name is checked like any).
  defp target_event("add_named", _params, socket) do
    settings = settings(socket.assigns.settings)
    row = %{"output" => "outputs", "to" => %{"in" => "vars", "name" => ""}}
    report(socket, put_rows(settings, rows(settings) ++ [row]))
  end

  defp target_event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        report(socket, put_rows(settings, rows))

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
    socket |> assign(check: check(settings), generate_note: nil) |> report(settings)
  end

  # What the plugin refuses in the settings as they stand, nil for none.
  # The settings as edited, checked as the save checks them: their errors
  # by key (`Alternera.Plugin.Settings.errors/2`), nil when they pass.
  defp check(settings) do
    case Settings.errors(Script, settings) do
      [] ->
        nil

      errors ->
        Logger.warning(
          "ScriptEditor: the settings as edited are refused: " <>
            Enum.map_join(errors, "; ", &Settings.message(Script, &1))
        )

        errors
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

  # The pipeline editor hears of a change only when the settings changed
  # (the editor base's `put_settings/2`).
  defp report(socket, settings) do
    if settings == socket.assigns.settings,
      do: {:noreply, socket},
      else: {:noreply, socket |> put_settings(settings) |> recheck_targets(settings)}
  end

  # A change to the To rows or the declared named values is checked at
  # once, as the source is while it is typed: two rows writing one place
  # show as they are picked, a name that is no Lua name as it is typed,
  # not when the save refuses them. A source still being typed keeps its
  # own check.
  @checked_keys ["target", "targets", "outputs"]

  defp recheck_targets(socket, settings) do
    if Map.take(settings, @checked_keys) ==
         Map.take(settings(socket.assigns[:checked_targets] || %{}), @checked_keys) and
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

    base =
      case settings do
        %{"outputs" => list} when is_list(list) -> Map.put(base, "outputs", list)
        _none -> base
      end

    base =
      case settings do
        %{"memory_limit" => limit} when limit != nil -> Map.put(base, "memory_limit", limit)
        _automatic -> base
      end

    base =
      case settings do
        %{"starting_heap_kib" => kib} when kib != nil -> Map.put(base, "starting_heap_kib", kib)
        _automatic -> base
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

  # The names an Output row's key is suggested from: the declared ones, or
  # without a declaration those the source assigns in its `outputs` table.
  defp key_suggestions(settings), do: %{"outputs" => DeclaredOutputs.keys(settings)}

  # The declared entries as stored, `[]` without a list.
  defp declared_list(settings) do
    case settings["outputs"] do
      list when is_list(list) -> list
      _none -> []
    end
  end

  # An emptied list is no declaration: the setting goes, and the keys are
  # the source's again.
  defp put_declared(settings, []), do: Map.delete(settings, "outputs")
  defp put_declared(settings, list), do: Map.put(settings, "outputs", list)

  defp memory_field(name, prefix) do
    cond do
      name == "#{prefix}-memory-mib" -> {:ok, "flat", "mib"}
      name == "#{prefix}-memory-factor" -> {:ok, "body", "factor"}
      true -> :error
    end
  end

  # The mode already set keeps its number.
  defp put_memory_mode(settings, mode) do
    cond do
      memory_mode(settings) == mode ->
        {:ok, settings}

      mode == "automatic" ->
        {:ok, Map.delete(settings, "memory_limit")}

      mode == "flat" ->
        limit = %{
          "mode" => "flat",
          "mib" => min(MemoryLimit.default_mib(), MemoryLimit.ceiling_mib())
        }

        {:ok, Map.put(settings, "memory_limit", limit)}

      stream?(settings) ->
        {:error, "Body × needs the step to hold its body"}

      true ->
        limit = %{"mode" => "body", "factor" => MemoryLimit.default_factor()}
        {:ok, Map.put(settings, "memory_limit", limit)}
    end
  end

  defp memory_mode(settings) do
    case settings["memory_limit"] do
      nil -> "automatic"
      %{"mode" => "body"} -> "body"
      _flat -> "flat"
    end
  end

  defp drop_body_limit(settings) do
    if memory_mode(settings) == "body", do: Map.delete(settings, "memory_limit"), else: settings
  end

  defp stream?(settings), do: shown_mode(settings, settings["source"]) == "stream"

  # The mode set, or the source's own.
  defp shown_mode(settings, source),
    do: settings["mode"] || if(Reads.each?(source || ""), do: "stream", else: "full_body")

  # The names the source assigns that the list does not declare.
  defp undeclared(settings),
    do: Reads.output_names(settings["source"]) -- DeclaredOutputs.names(settings)

  # The save's or the check's errors about the declaration: each entry's
  # first, by its place from 0 below `count` (`RowErrors.split_keyed/6`
  # under `outputs`, the label `entry`), and the rest as text.
  defp declared_errors(keyed, count),
    do: RowErrors.split_keyed(keyed, [], "outputs", "entry", count)

  # The settings errors by key: the host's, else the plugin's own while the
  # save refused the settings, else the check's of the settings as edited.
  defp keyed(%{setting_errors: [_ | _] = errors}, _settings), do: errors
  defp keyed(%{errors: [_ | _]}, settings), do: Settings.errors(Script, settings)
  defp keyed(%{check: check}, _settings), do: check || []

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
  # Only the To list's own errors: by their key, under `targets` or
  # `target`.
  defp to_error?(%SettingError{key: [key | _]}), do: key in ["targets", "target"]

  defp memory_error?(error), do: SettingError.at?(error, ["memory_limit"])
  defp heap_error?(error), do: SettingError.at?(error, ["starting_heap_kib"])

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
  defp error_marker(messages) do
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

  # What the Named values part reads of the declared list: its entries,
  # each entry's message, the messages that belong to no entry, and how the
  # list and the source disagree.
  defp declared_assigns(settings, declared_keyed) do
    declared = declared_list(settings)
    {declared_errors, declared_rest} = declared_errors(declared_keyed, length(declared))

    [
      declared: declared,
      declared_errors: declared_errors,
      declared_rest: declared_rest,
      undeclared: if(declared == [], do: [], else: undeclared(settings)),
      unassigned: DeclaredOutputs.names(settings) -- Reads.output_names(settings["source"]),
      max_declared: DeclaredOutputs.max(),
      suggested_rename: DeclaredOutputs.suggested_rename(settings)
    ]
  end

  @doc "The setting keys `advanced/1` shows, so their refusal opens the section."
  @spec advanced_keys() :: [String.t()]
  def advanced_keys, do: ["memory_limit", "starting_heap_kib"]

  @doc """
  The step's Memory limit and Starting heap, for the step card's Advanced
  section: the limit's mode (Automatic, Flat, Body ×) and number, the
  heap's KiB, what each comes to, and what is refused in them, as they are
  edited and after a refused save. `target` is where their events go, this
  editor's component.
  """
  attr :prefix, :string, required: true
  attr :settings, :map, required: true
  attr :target, :any, required: true

  def advanced(assigns) do
    settings = settings(assigns.settings)
    limit = settings["memory_limit"]
    mode = memory_mode(settings)

    assigns =
      assign(assigns,
        mode: mode,
        number: if(is_map(limit), do: memory_number(limit, mode)),
        stream?: stream?(settings),
        messages: memory_messages(settings),
        note: memory_note(mode, limit),
        heap: settings["starting_heap_kib"],
        heap_range: StartingHeap.range(),
        heap_messages: heap_messages(settings),
        heap_note: heap_note(settings["starting_heap_kib"], limit)
      )

    ~H"""
    <div id={"#{@prefix}-memory"} class="space-y-1">
      <span
        id={"#{@prefix}-memory-label"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        Memory limit
      </span>
      <div class="flex flex-wrap items-center gap-2">
        <div
          id={"#{@prefix}-memory-mode"}
          role="radiogroup"
          aria-labelledby={"#{@prefix}-memory-label"}
          aria-describedby={"#{@prefix}-memory-note"}
          class="alternera-segmented"
        >
          <button
            :for={{mode, label} <- [{"automatic", "Automatic"}, {"flat", "Flat"}, {"body", "Body ×"}]}
            type="button"
            id={"#{@prefix}-memory-mode-#{mode}"}
            role="radio"
            aria-checked={to_string(@mode == mode)}
            phx-click="set_memory_mode"
            phx-value-mode={mode}
            phx-target={@target}
            disabled={mode == "body" and @stream?}
            title={
              if mode == "body" and @stream?,
                do: "Body × needs the step to hold its body, which Stream mode does not"
            }
            class="alternera-segment px-3"
          >
            {label}
          </button>
        </div>
        <span
          :if={@mode == "flat"}
          class="inline-flex items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
        >
          <input
            type="number"
            id={"#{@prefix}-memory-mib"}
            name={"#{@prefix}-memory-mib"}
            value={@number}
            min="1"
            max={MemoryLimit.ceiling_mib()}
            step="1"
            aria-label="Memory limit in MiB"
            aria-invalid={@messages != [] && "true"}
            phx-change={memory_change(@target)}
            phx-debounce="500"
            class={["alternera-input-sm w-20", @messages != [] && "alternera-input-error"]}
          /> MiB
        </span>
        <span
          :if={@mode == "body"}
          class="inline-flex items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
        >
          <input
            type="number"
            id={"#{@prefix}-memory-factor"}
            name={"#{@prefix}-memory-factor"}
            value={@number}
            min="1"
            step="1"
            aria-label="Memory limit as a multiple of the body"
            aria-invalid={@messages != [] && "true"}
            phx-change={memory_change(@target)}
            phx-debounce="500"
            class={["alternera-input-sm w-20", @messages != [] && "alternera-input-error"]}
          /> × the body
        </span>
      </div>
      <p id={"#{@prefix}-memory-note"} class="text-xs text-gray-600 dark:text-gray-300">{@note}</p>
      <ul
        :if={@messages != []}
        id={"#{@prefix}-memory-error"}
        class="text-xs text-red-600 dark:text-red-400 space-y-1"
      >
        <li :for={message <- @messages}>{message}</li>
      </ul>
    </div>
    <div id={"#{@prefix}-heap"} class="mt-3 space-y-1">
      <label
        for={"#{@prefix}-starting-heap"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        Starting heap (KiB)
      </label>
      <input
        type="number"
        id={"#{@prefix}-starting-heap"}
        name={"#{@prefix}-starting-heap"}
        value={@heap}
        min={elem(@heap_range, 0)}
        max={elem(@heap_range, 1)}
        step="1"
        placeholder="Automatic"
        aria-describedby={"#{@prefix}-heap-note"}
        aria-invalid={@heap_messages != [] && "true"}
        phx-change={JS.push("starting_heap_value", target: @target)}
        phx-debounce="500"
        class={["alternera-input-sm w-28", @heap_messages != [] && "alternera-input-error"]}
      />
      <p id={"#{@prefix}-heap-note"} class="text-xs text-gray-600 dark:text-gray-300">
        {@heap_note}
      </p>
      <ul
        :if={@heap_messages != []}
        id={"#{@prefix}-heap-error"}
        class="text-xs text-red-600 dark:text-red-400 space-y-1"
      >
        <li :for={message <- @heap_messages}>{message}</li>
      </ul>
    </div>
    """
  end

  # The target goes with the push: the client sends an input's plain
  # `phx-change` to its form's own target, the pipeline editor, when the
  # input's is a selector.
  defp memory_change(target), do: JS.push("memory_value", target: target)

  defp memory_number(limit, "flat"), do: Map.get(limit, "mib", MemoryLimit.default_mib())
  defp memory_number(limit, _body), do: Map.get(limit, "factor", MemoryLimit.default_factor())

  # Checked only when it is set: the check is the whole step's, and this
  # is drawn with the card.
  defp memory_messages(%{"memory_limit" => _limit} = settings) do
    for error <- Settings.errors(Script, settings), memory_error?(error), do: error.message
  end

  defp memory_messages(_automatic), do: []

  # In the field's words, not the setting key's.
  defp heap_messages(%{"starting_heap_kib" => _kib} = settings) do
    for error <- Settings.errors(Script, settings), heap_error?(error) do
      String.replace_prefix(error.message, "starting_heap_kib", "Starting heap")
    end
  end

  defp heap_messages(_automatic), do: []

  defp heap_note(nil, _limit) do
    "The memory each call starts with: 256 KiB, or more when the script turns the whole body " <>
      "into tables. A larger one can speed up a script that builds a lot."
  end

  # What a Flat limit allows is known here; the others follow the body.
  defp heap_note(kib, %{"mode" => "flat", "mib" => mib})
       when is_integer(kib) and is_integer(mib) and kib > mib * 32 do
    "Held to #{mib * 32} KiB, 1/32 of the Memory limit."
  end

  defp heap_note(_kib, _limit) do
    "Every call takes this at once, up to 1/32 of its memory limit. " <>
      "Over 1024 KiB it is reserved before the script runs."
  end

  defp memory_note("automatic", _limit) do
    "128 MiB for one call, or 128 × what the script takes in when that is more."
  end

  defp memory_note("flat", limit) do
    most =
      "At most #{MemoryLimit.ceiling_mib()} MiB per call on this node; on a large body " <>
        "Automatic may give more."

    case limit do
      %{"mib" => mib} when is_integer(mib) and mib > 128 ->
        most <> " What is over the automatic limit is reserved before the script runs."

      _within ->
        most
    end
  end

  defp memory_note("body", limit) do
    factor =
      case limit do
        %{"factor" => factor} when is_integer(factor) -> factor
        _typed -> MemoryLimit.default_factor()
      end

    "#{factor} × the bodies the script gets, at least #{MemoryLimit.floor_mib()} MiB and at most " <>
      "#{MemoryLimit.ceiling_mib()} MiB per call on this node, or what Automatic gives when that is more."
  end

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)
    # Parsed once for what the render reads of the source.
    parsed = Reads.parsed(settings["source"] || "")
    each? = Reads.each?(parsed)

    rows = rows(settings)
    # The Memory limit's and the Starting heap's stand under them, in
    # Advanced (`advanced/1`).
    {advanced_keyed, keyed} =
      assigns |> keyed(settings) |> Enum.split_with(&(memory_error?(&1) or heap_error?(&1)))

    # A save error the plugin does not key (one about the whole pipeline)
    # stays with the script's.
    plain = if keyed == [] and advanced_keyed == [], do: assigns.errors, else: []
    messages = Enum.map(keyed, &Settings.message(Script, &1)) ++ plain
    {error_line, error_message} = error_marker(messages)
    {to_keyed, source_keyed} = Enum.split_with(keyed, &to_error?/1)
    # A row's own errors go to its picker, which marks its fields and
    # says why under them, in the section's words; the rest stay under it.
    {row_errors, to_messages} =
      RowErrors.split_keyed(to_keyed, [], "targets", "To row", length(rows), &to_words(&1, rows))

    {declared_keyed, source_keyed} =
      Enum.split_with(source_keyed, &match?(%SettingError{key: ["outputs" | _]}, &1))

    source_messages = Enum.map(source_keyed, &Settings.message(Script, &1)) ++ plain

    assigns =
      assigns
      |> assign(declared_assigns(settings, declared_keyed))
      |> assign(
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
        copied_unknown: DeclaredOutputs.copied_unknown(settings),
        max_kib: div(Script.Settings.max_source_bytes(), 1024),
        fields_json: fields_json(assigns.json_paths, settings["direction"]),
        settings: settings,
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        reads: Reads.analyse(parsed),
        each?: each?,
        mode: shown_mode(settings, parsed),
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
            <strong>Copy a value to a variable</strong> also puts one in a variable.
          </p>
          <p>
            For JSON, decode with <code class="font-mono">json.decode(req.body)</code>
            and return <code class="font-mono">json.encode(...)</code>, or change
            <code class="font-mono">res.json</code>
            (the body already as tables) and <code class="font-mono">return res.json</code>, which writes only your changes. For a body, a second return value sets the Content-Type header: <code class="font-mono">return json.encode(rows), "application/json"</code>; without one it stays as it was. For any other target it is ignored.
          </p>
          <p>
            For XML, <code class="font-mono">xml.decode(res.body)</code>
            gives an element tree (<code class="font-mono">name</code>, <code class="font-mono">attrs</code>, <code class="font-mono">children</code>) and
            <code class="font-mono">xml.encode(tree)</code>
            writes it back; <code class="font-mono">xml.find</code>, <code class="font-mono">xml.findall</code>, <code class="font-mono">xml.text</code>, <code class="font-mono">xml.attr</code>,
            <code class="font-mono">xml.element</code>
            and <code class="font-mono">xml.totable</code> (for JSON) work on it.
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
              declared={@declared}
              declared_errors={@declared_errors}
              declared_rest={@declared_rest}
              undeclared={@undeclared}
              unassigned={@unassigned}
              max_declared={@max_declared}
              suggested_rename={@suggested_rename}
              key_suggestions={@key_suggestions["outputs"]}
              copied_unknown={@copied_unknown}
              select_class={@select_class}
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
              <div class="flex items-center gap-1">
                <%!-- Marks every match in the source (the proxy's EditorFind
                  hook); Ctrl/Cmd+F in the editor comes here. --%>
                <.editor_find
                  id={"#{@prefix}-source-find"}
                  target_id={"#{@prefix}-source"}
                  placeholder="Find in script"
                  input_class="w-40"
                />
                <%!-- Formats the source with StyLua in a Web Worker
                  (`lua_format_worker.js`); a line says so when it does not
                  parse. --%>
                <button
                  :if={not @read_only}
                  type="button"
                  id={"#{@prefix}-source-format"}
                  phx-click={
                    Phoenix.LiveView.JS.dispatch("code-editor:format", to: "##{@prefix}-source")
                  }
                  title="Format the Lua source"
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
              data-format-worker-src={@format_worker_src}
              data-format-error={"#{@prefix}-source-format-error"}
              data-format-failed={"#{@prefix}-source-format-failed"}
              data-labelled-by={"#{@prefix}-source-label"}
              data-read-only={to_string(@read_only)}
              data-fields={@fields_json}
              data-error-line={@error_line}
              data-error-message={@error_message}
              data-find="true"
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
              Not valid Lua, so it was left as it is.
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
                in the <span class="font-mono">stream</span> line.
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
  attr :output_names, :list, required: true, doc: "the names the source assigns"
  attr :declared, :list, default: [], doc: "the declared named values, as stored"
  attr :declared_errors, :map, default: %{}, doc: "an entry's message by its place"
  attr :declared_rest, :list, default: [], doc: "the declaration's other messages"
  attr :undeclared, :list, default: [], doc: "assigned names a non-empty list lacks"
  attr :unassigned, :list, default: [], doc: "declared names the source assigns nowhere"
  attr :max_declared, :integer, default: 32

  attr :suggested_rename, :any,
    default: nil,
    doc: "`{declared, assigned}` when the script assigns one name in place of one declared"

  attr :key_suggestions, :list, default: [], doc: "the names a Copy row is offered"

  attr :copied_unknown, :list,
    default: [],
    doc: "the names Copy rows copy that the script neither declares nor assigns"

  attr :select_class, :string, default: "alternera-input-sm"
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
        ref: "steps.#{id}",
        # A declared entry's field captions, as the parameters' are.
        caption_class: "truncate text-xs text-gray-600 dark:text-gray-300"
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
        <%= if @declared == [] do %>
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
          <p id={"#{@prefix}-declare-note"} class="text-xs text-gray-500 dark:text-gray-300">
            Declare them to offer their names to the steps after this one, and to rename them with the steps that read them.
          </p>
          <button
            type="button"
            id={"#{@prefix}-declare"}
            phx-click="fill_declared"
            phx-target={@myself}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
          >
            <.icon name="hero-plus" class="w-3 h-3" />
            {if @output_names == [], do: "Declare a named value", else: "Declare these"}
          </button>
        <% else %>
          <p id={"#{@prefix}-named-help"} class="text-xs text-gray-500 dark:text-gray-300">
            Declared: the script sets them, and the steps after it read <code class="font-mono">{"#{@ref}.outputs.<name>"}</code>.
          </p>
          <div id={"#{@prefix}-declared"} class="space-y-2">
            <%!-- One box per entry, each field captioned, as the pipeline's
                 parameters and a Call step's inputs are. --%>
            <div
              :for={{entry, at} <- Enum.with_index(@declared)}
              id={"#{@prefix}-declared-#{at}"}
              class="alternera-field-group relative space-y-1.5"
            >
              <%!-- Remove, in the box's top right corner, beside the Name caption. --%>
              <button
                type="button"
                id={"#{@prefix}-declared-#{at}-remove"}
                phx-click="remove_declared"
                phx-value-index={at}
                phx-target={@myself}
                aria-label={"Remove named value #{entry["name"] || at + 1}"}
                title="Remove named value"
                class="alternera-icon-btn absolute top-0.5 right-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
              >
                <.icon name="hero-trash" class="h-3.5 w-3.5" />
              </button>
              <%!-- Captions are labels beside their fields, not around them:
                   around the name's suggestion list, a click on a suggestion
                   would count as one on the input and open the list again. --%>
              <div class="flex flex-wrap items-end gap-2 pr-6">
                <div class="flex flex-col gap-0.5 grow basis-32 min-w-0">
                  <label for={"#{@prefix}-declared-#{at}-name"} class={@caption_class}>Name</label>
                  <%!-- Suggests the names the script sets that the list does
                       not declare yet. --%>
                  <.suggest_input
                    id={"#{@prefix}-declared-#{at}-name"}
                    name={"#{@prefix}-declared-#{at}-name"}
                    value={entry["name"] || ""}
                    suggestions={@undeclared}
                    placeholder="name"
                    aria-label={"Named value #{at + 1}: name"}
                    aria-invalid={@declared_errors[at] && "true"}
                    phx-change="declared"
                    phx-debounce="blur"
                    phx-target={@myself}
                    spellcheck="false"
                    wrapper_class="w-full"
                    class={[
                      "alternera-input-sm w-full font-mono",
                      @declared_errors[at] && "alternera-input-error"
                    ]}
                  />
                </div>
                <div class="flex flex-col gap-0.5 w-24 shrink-0">
                  <label for={"#{@prefix}-declared-#{at}-type"} class={@caption_class}>Type</label>
                  <select
                    id={"#{@prefix}-declared-#{at}-type"}
                    name={"#{@prefix}-declared-#{at}-type"}
                    aria-label={"Named value #{at + 1}: type"}
                    phx-change="declared"
                    phx-target={@myself}
                    class={[@select_class, "w-full"]}
                  >
                    <option
                      :for={type <- DeclaredOutputs.types()}
                      value={type}
                      selected={(entry["type"] || "text") == type}
                    >
                      {type}
                    </option>
                  </select>
                </div>
              </div>
              <div class="flex flex-col gap-0.5 min-w-0">
                <label for={"#{@prefix}-declared-#{at}-description"} class={@caption_class}>
                  Description
                </label>
                <input
                  type="text"
                  id={"#{@prefix}-declared-#{at}-description"}
                  name={"#{@prefix}-declared-#{at}-description"}
                  value={entry["description"] || ""}
                  placeholder="optional"
                  aria-label={"Named value #{at + 1}: description"}
                  phx-change="declared"
                  phx-debounce="300"
                  phx-target={@myself}
                  autocomplete="off"
                  class="alternera-input-sm w-full min-w-0"
                />
              </div>
              <p
                :if={@declared_errors[at]}
                id={"#{@prefix}-declared-#{at}-error"}
                class="text-xs text-red-600 dark:text-red-400"
              >
                {@declared_errors[at]}
              </p>
              <p
                :if={!@declared_errors[at] and (entry["name"] || "") in @unassigned}
                id={"#{@prefix}-declared-#{at}-unassigned"}
                class="text-xs text-amber-700 dark:text-amber-300"
              >
                The script assigns it nowhere.
              </p>
            </div>
          </div>
          <p
            :if={@suggested_rename}
            id={"#{@prefix}-declared-rename"}
            class="text-xs text-gray-700 dark:text-gray-200"
          >
            The script assigns <code class="font-mono">{elem(@suggested_rename, 1)}</code>
            and not <code class="font-mono">{elem(@suggested_rename, 0)}</code>.
            <button
              type="button"
              id={"#{@prefix}-declared-rename-button"}
              phx-click="rename_declared"
              phx-value-from={elem(@suggested_rename, 0)}
              phx-value-to={elem(@suggested_rename, 1)}
              phx-target={@myself}
              class="ml-1 alternera-btn alternera-btn-outline alternera-btn-xs"
            >
              Rename {elem(@suggested_rename, 0)} to {elem(@suggested_rename, 1)}
            </button>
          </p>
          <p
            :if={@undeclared != [] and !@suggested_rename}
            id={"#{@prefix}-undeclared"}
            class="text-xs text-amber-700 dark:text-amber-300"
          >
            The script also assigns <code class="font-mono">{Enum.join(@undeclared, ", ")}</code>, not declared.
          </p>
          <ul
            :if={@declared_rest != []}
            id={"#{@prefix}-declared-errors"}
            class="space-y-1 text-xs text-red-600 dark:text-red-400"
          >
            <li :for={message <- @declared_rest}>{message}</li>
          </ul>
          <div class="flex flex-wrap items-center gap-2">
            <button
              :if={length(@declared) < @max_declared}
              type="button"
              id={"#{@prefix}-declared-add"}
              phx-click="add_declared"
              phx-target={@myself}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
            >
              <.icon name="hero-plus" class="w-3 h-3" /> Declare a named value
            </button>
            <button
              :if={@undeclared != []}
              type="button"
              id={"#{@prefix}-declared-fill"}
              phx-click="fill_declared"
              phx-target={@myself}
              class="alternera-btn alternera-btn-outline alternera-btn-xs"
            >
              Fill from the script
            </button>
          </div>
        <% end %>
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
              suggestions={@key_suggestions}
              placeholder="pick a named value (empty: all, as one object)"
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
            :if={String.trim(row["key"] || "") in @copied_unknown}
            id={"#{@prefix}-to-#{at}-unknown"}
            class="text-xs text-amber-700 dark:text-amber-300"
          >
            The script neither declares nor assigns {String.trim(row["key"])}: this copies nothing.
          </p>
          <p
            :if={not handed_on?(row)}
            id={"#{@prefix}-to-#{at}-into-message"}
            class="text-xs text-amber-700 dark:text-amber-300"
          >
            This writes into the message. Changing the message is usually the returned value's job.
          </p>
        </div>
        <%!-- Always offered: a script may set a name the editor does not
             read from its text (`outputs["x-y"]`, a loop), declared or not. --%>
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
