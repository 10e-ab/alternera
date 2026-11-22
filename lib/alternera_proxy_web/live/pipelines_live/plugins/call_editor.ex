defmodule AlterneraProxyWeb.PipelinesLive.Plugins.CallEditor do
  @moduledoc """
  Editor for a Call step's settings (`AlterneraProxy.Pipelines.Constructs.Call`), mounted
  by the pipeline editor once per step: **Pipeline**, a select of the
  tenant's other pipelines by name, stored as `pipeline_id` (the id, so
  renaming the callee does not break the call).

  When the chosen pipeline calls this one back, directly or through the
  pipelines it calls, or is this pipeline itself, a note says so
  (`<prefix>-cycle`): cycles are allowed, and a request that loops fails
  with `depth_exceeded` once calls nest `Runner.max_call_depth/0` deep. A
  stored call to a pipeline the list does not have (deleted, or not
  readable) is shown as its id, and save refuses it.

  **Inputs** (`inputs`, spec 056 S4): once a pipeline is chosen, one text
  field per input it reads (`<prefix>-input-<name>`, the names the
  pipeline editor computed with `Pipelines.CallInputs.refs/1` when it read
  the list), which suggests the `${…}` references this step can read as
  `${` is typed (`SuggestInput` in `"template"` mode,
  `TemplateSuggestions`). A value typed there is stored as `%{"name" => name, "value"
  => text}`, a template resolved in this exchange; an empty one removes
  the input. An input stored with `from` (a place, set through the API or
  the assistant) shows that place instead of the text field, in the
  `LocationPicker` the inline rows use (`<prefix>-input-<name>-loc-source-…`,
  `input_source`): its place can be changed there, and its "Text or a
  template" kind turns it into a template field (an empty one passes
  nothing, so it is dropped). A stored input the pipeline no longer reads
  is shown too, marked, so it can be cleared.

  A callee that declares parameters (`parameters`, spec 059 FR-003,
  `Pipelines.Declarations`) gets its declaration instead of the inferred
  names: the required ones first (`<prefix>-input-<name>-required`), then
  the optional ones, each group in declared order, a default as the
  field's placeholder and the description as the hint under it
  (`<prefix>-input-<name>-hint`). A stored input it does not declare is
  shown too, marked, so it can be cleared. Only its input parameters are
  fields: an inner parameter (spec 059 Q10) is filled by the pipelines
  inside it, never by a caller, and a callee that declares only wrapper
  parameters takes no input.

  A stored input has **Don't pass when empty** (`<prefix>-input-<name>-omit`,
  spec 059 FR-010): checked, the row carries `"omit_empty" => true` and a
  value that resolves or reads as `""` is not passed, so the callee's
  default applies; unchecked, the key is removed.

  **To** (`targets`), the `TargetList` of the call's one output, `body`
  (the called pipeline's result, `Constructs.Call.outputs/0`): none by
  default, and left out of the settings while there are none: the result
  is then only kept, for later steps to read. Among an Implementation's own
  steps a row to Response body makes it the response.

  A For each step (`AlterneraProxy.Pipelines.Constructs.ForEach`, `plugin` is
  `"for_each"`) is edited here too, with the same pipeline, inputs and To
  rows and four fields more: **Each** (`each`, a `LocationPicker` source,
  which reports through `location`), **If an element fails**
  (`on_item_error`), **If there are no elements** (`on_empty`) and **At
  most** (`max_items`), the last three left out of the settings at their
  defaults. Its To rows have a second output, `errors`.

  Above the pipeline a For each has a segmented control
  (`<prefix>-mode`, `set_mode`): **Pipeline** or **Inline steps**. Inline
  steps sets `"inline" => true` and removes `pipeline_id`, which Pipeline
  puts back while the step stays open; the document then gives the step its `"steps"` (`Editing.Document`), which the
  pipeline editor and the flow draw and edit, and Pipeline sets
  `"inline" => false`, leaving those steps parked until a save. The mark
  is the editor's only: the stored step runs its own steps when it holds
  them (`Pipelines.Node`). Inline, there
  is no callee to take the inputs from, so **Inputs** are free rows
  (`<prefix>-row-<n>`, from 0): a name (`-name`) and its source, a
  `LocationPicker` with a Text or a template kind beside the places
  (`input_row`, `add_input_row`, `remove_input_row`), `item` and `index`
  being the loop's own. **Make it a pipeline** (`<prefix>-make-pipeline`,
  `LoopPipeline`) asks the pipeline editor to turn the steps into a
  private pipeline.

  An Async step (`AlterneraProxy.Pipelines.Constructs.Async`, `plugin` is
  `"async"`) has the same Pipeline or Inline steps control (labelled
  "What the step starts"), the same inputs and Make it a pipeline, no
  `item` or `index` and no To rows: the run is detached and gives nothing
  back. Its own fields (`<prefix>-run`), each left out of the settings at
  its default: **Run as** (`proxy_user_id`, the granted proxy users, the
  exchange's own when none), **Run timeout (ms)** (`run_timeout_ms`), **If
  no run slot is free** (`when_full`: fail or skip), **At most at once**
  (`max_parallel`) and **Record runs** (`record_runs`, a switch:
  `toggle_record_runs`).

  A save error about an input (`Call: input N: …` or `For each: input N:
  …`, `Plugin.RowError`) shows at that input: in an inline row, under
  its name (`<prefix>-row-<n>-name-error`) when the name is the trouble
  (missing, passed twice, one the loop sets) and under its source
  (`<prefix>-row-<n>-loc-source-error`) otherwise; under the called
  pipeline's field of that name (`<prefix>-input-<name>-error`); and
  above the inputs (`<prefix>-inputs-error-<n>`) when neither shows it,
  as for an input with no name. A For each's refusal of its array
  (`For each: each: …`) shows at the Each picker.

  Every change keeps the settings it does not touch.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `plugin`, `settings` (with the step's side in `direction`), `errors`,
  `read_only`, `steps_before`, `pipelines` (`%{id, name, inputs, parameters}` of the tenant's other
  pipelines),
  `pipeline_id` (this pipeline's, nil when new), `calls_back` (the ids of
  the pipelines that call this one back), `json_paths`, `name_hints` and
  `notify`. The pipeline and the inputs report through `change`, the To
  list through `targets`, `add_target` and `remove_target`. The settings
  go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]
  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.Constructs.Async
  alias AlterneraProxy.Pipelines.Constructs.Call
  alias AlterneraProxy.Pipelines.Constructs.ForEach
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.RowErrors
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugin.RowError
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents

  @input_class "alternera-input-sm w-full"
  # An Async's own fields, by the DOM id suffix that names them.
  @async_fields ~w(proxy-user run-timeout when-full max-parallel)
  @select_class "alternera-input-sm"

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:editing_in, fn -> nil end)
     |> assign_new(:pipelines, fn -> [] end)
     |> assign_new(:pipeline_id, fn -> nil end)
     |> assign_new(:calls_back, fn -> MapSet.new() end)
     |> assign_new(:plugin, fn -> "call" end)
     |> assign_new(:steps_before, fn -> [] end)
     |> assign_new(:exchange_id, fn -> nil end)
     |> assign_new(:json_paths, fn -> %{} end)
     |> assign_new(:name_hints, fn -> %{} end)
     |> assign_new(:granted_proxy_users, fn -> [] end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "CallEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # Pipeline or Inline steps: neither drops the step's list, which lives
  # on the node.
  def handle_event("set_mode", %{"mode" => mode}, socket) when mode in ["pipeline", "inline"] do
    settings = settings(socket.assigns.settings)

    socket
    |> assign(:left_pipeline, callee_of(settings, socket))
    |> put_settings(switched(settings, mode, socket.assigns[:left_pipeline]))
  end

  # Async's Record runs, a switch: on is the default, stored as nothing.
  def handle_event("toggle_record_runs", _params, socket) do
    settings = settings(socket.assigns.settings)

    settings =
      if Map.get(settings, "record_runs", true),
        do: Map.put(settings, "record_runs", false),
        else: Map.delete(settings, "record_runs")

    put_settings(socket, settings)
  end

  def handle_event("make_pipeline", _params, socket) do
    Editor.request_loop_pipeline(socket.assigns)
    {:noreply, socket}
  end

  def handle_event("add_input_row", _params, socket) do
    settings = settings(socket.assigns.settings)
    row = %{"name" => "", "from" => %{"in" => "vars", "name" => ""}}
    put_settings(socket, Map.put(settings, "inputs", inputs(settings) ++ [row]))
  end

  def handle_event("remove_input_row", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case Integer.parse(to_string(row)) do
      {at, ""} when at >= 0 ->
        put_settings(socket, put_inputs(settings, List.delete_at(inputs(settings), at)))

      _other ->
        Logger.warning("CallEditor ignored remove_input_row #{inspect(row)}")
        {:noreply, socket}
    end
  end

  # A free input row's name or source.
  def handle_event("input_row", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    rows = inputs(settings)

    with [field] <- Map.get(params, "_target"),
         {at, "-" <> part} <- Integer.parse(String.replace_prefix(field, "#{prefix}-row-", "")),
         %{} = row <- Enum.at(rows, at),
         {:ok, row} <- change_row(row, part, params, field, "#{prefix}-row-#{at}", side(settings)) do
      put_settings(socket, Map.put(settings, "inputs", List.replace_at(rows, at, row)))
    else
      _other ->
        Logger.warning("CallEditor ignored an input row change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("change", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    pipeline = "#{prefix}-pipeline"
    settings = settings(raw)

    on_error = "#{prefix}-on-item-error"
    on_empty = "#{prefix}-on-empty"
    max_items = "#{prefix}-max-items"
    async_fields = Map.new(@async_fields, &{"#{prefix}-#{&1}", &1})

    case {Map.get(params, "_target"), Map.get(params, pipeline)} do
      # The select; a change event without `_target` is the select's too.
      {target, id} when is_binary(id) and target in [nil, [pipeline]] ->
        put_settings(socket, put_pipeline(settings, String.trim(id)))

      {[name], _id} when is_map_key(async_fields, name) ->
        field = Map.fetch!(async_fields, name)
        put_settings(socket, put_async(settings, field, Map.get(params, name)))

      {[^on_error], _id} ->
        put_settings(socket, put_on_item_error(settings, Map.get(params, on_error)))

      {[^on_empty], _id} ->
        put_settings(socket, put_on_empty(settings, Map.get(params, on_empty)))

      {[^max_items], _id} ->
        put_settings(socket, put_max_items(settings, Map.get(params, max_items)))

      {[name], _id} when is_map_key(params, name) ->
        input_change(socket, settings, name, Map.fetch!(params, name))

      _other ->
        Logger.warning("CallEditor ignored a change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  # For each's array.
  def handle_event("location", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    side = side(settings)

    case LocationPicker.changed(params, prefix, %{"source" => each(settings)}, side) do
      {:ok, changed} ->
        # The picker drops the side's whole body, its default; Each has a
        # default of its own, so the body is written out.
        default = %{"in" => LocationPicker.default_body("source", side)}
        put_settings(socket, Map.put(settings, "each", Map.get(changed, "source", default)))

      :error ->
        Logger.warning("CallEditor ignored a location change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  # A called pipeline's field stored with `from`: its picker
  # (`<prefix>-input-<name>-loc-source-…`). Its "Text or a template" kind
  # turns it into a template field; an empty one passes nothing, as an
  # emptied field does, so it is dropped.
  def handle_event("input_source", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    rows = inputs(settings)

    with [field] <- Map.get(params, "_target"),
         [name, _part] <-
           field
           |> String.replace_prefix("#{prefix}-input-", "")
           |> String.split("-loc-", parts: 2),
         at when is_integer(at) <- Enum.find_index(rows, &(&1["name"] == name)),
         {:ok, row} <-
           change_row(
             Enum.at(rows, at),
             "loc-",
             params,
             field,
             "#{prefix}-input-#{name}",
             side(settings)
           ) do
      rows =
        case row do
          %{"value" => ""} -> List.delete_at(rows, at)
          row -> List.replace_at(rows, at, row)
        end

      put_settings(socket, put_inputs(settings, rows))
    else
      _other ->
        Logger.warning("CallEditor ignored an input source change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  # A stored input's "Don't pass when empty".
  def handle_event("omit", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    omit = "#{prefix}-omit-"

    with [field] <- Map.get(params, "_target"),
         name when name != field <- String.replace_prefix(field, omit, ""),
         true <- Enum.any?(inputs(settings), &(&1["name"] == name)) do
      put_settings(socket, put_omit(settings, name, Map.get(params, field) == "true"))
    else
      _other ->
        Logger.warning("CallEditor ignored an omit change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  # A To row's output or location.
  def handle_event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    case TargetList.changed(
           params,
           prefix,
           rows(settings),
           side(settings),
           outputs(socket.assigns)
         ) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("CallEditor ignored a To row change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("add_target", _params, socket) do
    settings = settings(socket.assigns.settings)
    rows = TargetList.add(rows(settings), outputs(socket.assigns))
    put_settings(socket, put_rows(settings, rows))
  end

  def handle_event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("CallEditor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("CallEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp change_row(row, "name", params, field, _prefix, _side),
    do: {:ok, Map.put(row, "name", String.trim(to_string(Map.get(params, field))))}

  defp change_row(row, "loc-" <> _part, params, _field, prefix, side) do
    with {:ok, changed} <-
           LocationPicker.changed(params, prefix, %{"source" => row_source(row)}, side) do
      default = %{"in" => LocationPicker.default_body("source", side)}
      {:ok, put_row_source(row, Map.get(changed, "source", default))}
    end
  end

  defp change_row(_row, _part, _params, _field, _prefix, _side), do: :error

  # A row's source as the picker holds it: a template as a kind of its
  # own, `value`, beside the places.
  defp row_source(%{"value" => value}), do: %{"in" => "value", "name" => value}
  defp row_source(%{"from" => from}), do: from
  defp row_source(_row), do: %{"in" => "value", "name" => ""}

  defp put_row_source(row, %{"in" => "value"} = source) do
    row
    |> Map.take(["name", "omit_empty"])
    |> Map.put("value", Map.get(source, "name", ""))
  end

  defp put_row_source(row, source),
    do: row |> Map.take(["name", "omit_empty"]) |> Map.put("from", source)

  # An input's field: only one the editor shows (the callee reads it, or
  # it is stored).
  defp input_change(socket, settings, field, value) when is_binary(value) do
    name = String.replace_prefix(field, "#{socket.assigns.prefix}-input-", "")

    if name != field and name in input_names(settings, socket.assigns.pipelines) do
      put_settings(socket, put_input(settings, name, value))
    else
      Logger.warning("CallEditor ignored a change of #{field}")
      {:noreply, socket}
    end
  end

  defp input_change(socket, _settings, field, value) do
    Logger.warning("CallEditor ignored a change of #{field} to #{inspect(value)}")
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

  # Inline holds no callee, so the one it left is kept here, for Pipeline
  # to put back while the step stays open.
  defp callee_of(settings, socket) do
    case Map.take(settings, ["pipeline_id", "pipeline_name"]) do
      empty when empty == %{} -> socket.assigns[:left_pipeline]
      callee -> callee
    end
  end

  defp switched(settings, "inline", _left) do
    settings |> Map.put("inline", true) |> Map.drop(["pipeline_id", "pipeline_name"])
  end

  defp switched(settings, "pipeline", left) do
    (left || %{}) |> Map.merge(settings) |> Map.put("inline", false)
  end

  defp put_pipeline(settings, ""), do: Map.delete(settings, "pipeline_id")
  defp put_pipeline(settings, id), do: Map.put(settings, "pipeline_id", id)

  # A value replaces the input of that name where it stands (a `from` one
  # too), or is added at the end; an empty value removes it.
  defp put_input(settings, name, value) do
    inputs = inputs(settings)

    inputs =
      cond do
        String.trim(value) == "" ->
          Enum.reject(inputs, &(&1["name"] == name))

        Enum.any?(inputs, &(&1["name"] == name)) ->
          Enum.map(inputs, fn
            %{"name" => ^name} = input ->
              Map.merge(%{"name" => name, "value" => value}, Map.take(input, ["omit_empty"]))

            input ->
              input
          end)

        true ->
          inputs ++ [%{"name" => name, "value" => value}]
      end

    put_inputs(settings, inputs)
  end

  defp put_inputs(settings, []), do: Map.delete(settings, "inputs")
  defp put_inputs(settings, inputs), do: Map.put(settings, "inputs", inputs)

  defp put_omit(settings, name, omit?) do
    inputs =
      Enum.map(inputs(settings), fn
        %{"name" => ^name} = input when omit? -> Map.put(input, "omit_empty", true)
        %{"name" => ^name} = input -> Map.delete(input, "omit_empty")
        input -> input
      end)

    Map.put(settings, "inputs", inputs)
  end

  # Every stored setting, string keys: a change keeps what it does not
  # touch. `targets` only when it has rows.
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)
    put_rows(settings, rows(settings))
  end

  defp settings(_settings), do: %{}

  defp selected(settings) do
    case Map.get(settings, "pipeline_id") do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp inputs(%{"inputs" => inputs}) when is_list(inputs), do: Enum.filter(inputs, &is_map/1)
  defp inputs(_settings), do: []

  # The save errors about inputs (`Call: input N: …`, `CallInputs.parse/2`
  # counting every stored entry from 1), placed where the editor shows
  # that input: `rows`, by the inline row (from 0), as `%{place: :name |
  # :source, text: …}`; `fields`, by the called pipeline's field name; and
  # `others`, the ones neither shows (an entry that is no object, a name
  # that is no field, a row past the last), for the line above the
  # inputs. `LocationPicker.role_of_error/1` keeps them all out of the
  # step's error box.
  defp input_errors(errors, settings, inline?, field_names) do
    stored = if is_list(settings["inputs"]), do: settings["inputs"], else: []
    {by_entry, rest} = RowErrors.split(errors, "input", length(stored))
    unplaced = Enum.filter(rest, &(LocationPicker.role_of_error(&1) == "input"))
    reasons = reasons_as_written(errors)

    # The inline row of each stored entry that is an object, by entry.
    row_of =
      stored
      |> Enum.with_index()
      |> Enum.filter(&is_map(elem(&1, 0)))
      |> Enum.with_index()
      |> Map.new(fn {{input, entry}, row} -> {entry, {row, input}} end)

    by_entry
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce(%{rows: %{}, fields: %{}, others: unplaced}, fn entry, acc ->
      reason = Map.fetch!(reasons, entry)

      case {Map.get(row_of, entry), inline?} do
        {{row, input}, true} ->
          put_in(acc, [:rows, row], %{
            place: input_place(reason),
            text: at_input(reason, input["name"])
          })

        {{_row, %{"name" => name}}, false} when is_binary(name) ->
          if name in field_names,
            do: put_in(acc, [:fields, name], at_input(reason, name)),
            else: unplaced_input(acc, entry, reason)

        _unplaced ->
          unplaced_input(acc, entry, reason)
      end
    end)
  end

  # For each's refusal of its array (`For each: each: …`), at the Each
  # picker, which names it already.
  defp each_error(errors) do
    case LocationPicker.error_for(errors, "each") do
      nil ->
        nil

      message ->
        message |> String.replace_prefix("For each: each: ", "") |> RowErrors.capitalize()
    end
  end

  defp name_error(%{place: :name, text: text}), do: text
  defp name_error(_row_error), do: nil

  defp source_error(%{place: :source, text: text}), do: text
  defp source_error(_row_error), do: nil

  # Whether a reason about an inline row is about its name (missing,
  # passed twice, one the loop sets itself) or about where it reads from.
  defp input_place(reason) do
    if String.starts_with?(reason, "an input needs a name") or
         String.ends_with?(reason, " is passed twice") or
         String.ends_with?(reason, "every iteration sets item and index itself"),
       do: :name,
       else: :source
  end

  # The first reason about each entry, as the plugin wrote it.
  defp reasons_as_written(errors) do
    Enum.reduce(errors || [], %{}, fn message, acc ->
      case RowError.parse(message, "input") do
        {entry, reason} -> Map.put_new(acc, entry, reason)
        nil -> acc
      end
    end)
  end

  # At the input, which shows its name, the reason does not repeat it:
  # `region is passed twice` reads `This input is passed twice`, and
  # `item_number: a request step cannot read …` loses its `item_number: `.
  defp at_input(reason, name) when is_binary(name) and name != "" do
    name = String.trim(name)

    cond do
      String.starts_with?(reason, name <> ": ") ->
        reason |> String.replace_prefix(name <> ": ", "") |> RowErrors.capitalize()

      String.starts_with?(reason, name <> " ") ->
        "This input " <> String.replace_prefix(reason, name <> " ", "")

      true ->
        RowErrors.capitalize(reason)
    end
  end

  defp at_input(reason, _name), do: RowErrors.capitalize(reason)

  # Said as `Input N: reason`, above the inputs.
  defp unplaced_input(acc, entry, reason),
    do: Map.update!(acc, :others, &(&1 ++ ["Input #{entry + 1}: #{reason}"]))

  defp inline?(settings), do: Map.get(settings, "inline") == true

  # The pipelines the select offers: private ones first, under headings
  # only when both kinds are there.
  defp target_groups(pipelines) do
    case Enum.split_with(pipelines, &Map.get(&1, :private?, false)) do
      {[], public} -> {:flat, public}
      {private, []} -> {:flat, private}
      {private, public} -> {:grouped, private, public}
    end
  end

  defp callee(settings, pipelines) do
    id = selected(settings)
    id && Enum.find(pipelines, &(&1.id == id))
  end

  # The chosen pipeline's declared input parameters, required ones first,
  # each group in declared order; [] when it declares none.
  defp callee_parameters(settings, pipelines) do
    parameters =
      for %{} = p <- declared_parameters(settings, pipelines),
          (param(p, "kind") || "input") == "input",
          do: p

    {required, optional} = Enum.split_with(parameters, &(param(&1, "required") == true))
    required ++ optional
  end

  defp declared_parameters(settings, pipelines) do
    case callee(settings, pipelines) do
      %{} = pipeline -> for %{} = p <- Map.get(pipeline, :parameters) || [], do: p
      _none -> []
    end
  end

  # Whether the chosen pipeline declares any parameter, of either kind: it
  # then takes only its input parameters.
  defp declares?(settings, pipelines), do: declared_parameters(settings, pipelines) != []

  # The names the chosen pipeline takes: its declared input parameters,
  # else the names it reads (computed when the pipeline editor read the
  # list).
  defp callee_inputs(settings, pipelines) do
    if declares?(settings, pipelines) do
      settings |> callee_parameters(pipelines) |> Enum.map(&param_name/1)
    else
      case callee(settings, pipelines) do
        %{} = pipeline -> Map.get(pipeline, :inputs, [])
        _none -> []
      end
    end
  end

  defp param(parameter, key),
    do: Map.get(parameter, key, Map.get(parameter, String.to_existing_atom(key)))

  defp param_name(parameter), do: parameter |> param("name") |> to_string() |> String.trim()

  # What "Don't pass when empty" leads to: the callee's default, a
  # missing required parameter, or (no default, or no declaration) an
  # input the called pipeline reads as missing.
  defp omit_label(nil), do: "Don't pass when empty"

  defp omit_label(parameter) do
    cond do
      param(parameter, "required") == true ->
        "Don't pass when empty (the call then fails with input_error)"

      default = default_placeholder(parameter) ->
        "Don't pass when empty (use the default, #{default})"

      true ->
        "Don't pass when empty"
    end
  end

  # A default as a placeholder: text as it is, any other value as JSON.
  defp default_placeholder(parameter) do
    case param(parameter, "default") do
      nil ->
        nil

      text when is_binary(text) ->
        text

      value ->
        case Jason.encode(value) do
          {:ok, json} ->
            json

          {:error, reason} ->
            Logger.warning("CallEditor: a parameter default is not JSON: #{inspect(reason)}")
            inspect(value)
        end
    end
  end

  # The fields shown: the callee's inputs, then the stored ones it does
  # not read.
  defp input_names(settings, pipelines) do
    stored =
      settings
      |> inputs()
      |> Enum.map(& &1["name"])
      |> Enum.filter(&CallInputs.name?/1)

    Enum.uniq(callee_inputs(settings, pipelines) ++ stored)
  end

  # Every output either plugin has: a stored row is shown as it is.
  defp rows(settings), do: TargetList.rows(settings, ForEach.outputs())

  # An empty variable until one is chosen: the array is usually in one.
  defp each(settings), do: settings["each"] || %{"in" => "vars", "name" => ""}

  defp outputs(%{plugin: "for_each"}), do: ForEach.outputs()
  defp outputs(_assigns), do: Call.outputs()

  defp put_on_item_error(settings, "collect"), do: Map.put(settings, "on_item_error", "collect")
  defp put_on_item_error(settings, _stop), do: Map.delete(settings, "on_item_error")

  defp put_on_empty(settings, value) when value in ["skip", "fail"],
    do: Map.put(settings, "on_empty", value)

  defp put_on_empty(settings, _run), do: Map.delete(settings, "on_empty")

  # A number the plugin takes, or else nothing: the default applies and
  # save has nothing to refuse.
  defp put_max_items(settings, text) do
    case Integer.parse(to_string(text)) do
      {count, ""} when count != 100 -> Map.put(settings, "max_items", count)
      _other -> Map.delete(settings, "max_items")
    end
  end

  # An Async's own fields, each left out at its default.
  defp put_async(settings, "proxy-user", value) do
    case String.trim(to_string(value)) do
      "" -> Map.delete(settings, "proxy_user_id")
      id -> Map.put(settings, "proxy_user_id", id)
    end
  end

  defp put_async(settings, "when-full", "skip"), do: Map.put(settings, "when_full", "skip")
  defp put_async(settings, "when-full", _fail), do: Map.delete(settings, "when_full")

  defp put_async(settings, "run-timeout", text),
    do: put_number(settings, "run_timeout_ms", text, Async.default_run_timeout_ms())

  defp put_async(settings, "max-parallel", text),
    do: put_number(settings, "max_parallel", text, nil)

  # A whole number as typed; an empty field or the default stores nothing.
  # A number out of range, or text that is no whole number ("1.5"), is
  # kept as typed, for the save to refuse where it shows, rather than
  # quietly falling back to the default.
  defp put_number(settings, key, text, default) do
    trimmed = String.trim(to_string(text))

    case Integer.parse(trimmed) do
      _empty when trimmed == "" -> Map.delete(settings, key)
      {^default, ""} -> Map.delete(settings, key)
      {number, ""} -> Map.put(settings, key, number)
      _not_whole -> Map.put(settings, key, trimmed)
    end
  end

  defp put_rows(settings, []), do: Map.delete(settings, "targets")
  defp put_rows(settings, rows), do: Map.put(settings, "targets", rows)

  defp side(%{"direction" => "response"}), do: "response"
  # The own Implementation steps, which may write the response.
  defp side(%{"direction" => "answer"}), do: "answer"
  defp side(_settings), do: "request"

  defp empty_targets_note("answer"),
    do:
      "The result is only kept, for later steps to read: add a Response body row to make it the response."

  defp empty_targets_note(_side),
    do: "The result is only kept, for later steps to read: add a row to write it somewhere."

  # A field's text and placeholder. A `from` input has no text: its
  # place shows in a picker instead (`from_of/1`).
  # A JSON boolean or number (from the API, before a save stores it as
  # text) shows as its text.
  defp field(%{"value" => value}) do
    case CallInputs.value_text(value) do
      {:ok, text} -> {text, "(not passed)"}
      :error -> {"", "(not passed)"}
    end
  end

  defp field(_input), do: {"", "(not passed)"}

  defp from_of(%{"from" => %{} = from}), do: from
  defp from_of(_input), do: nil

  # One input's field: its stored row (nil when none) and the callee's
  # declared parameter of that name (nil when it declares none).
  defp input_field(name, input, parameter, read?) do
    {value, placeholder} = field(input)

    placeholder =
      case {input, parameter && default_placeholder(parameter)} do
        {nil, default} when is_binary(default) -> default
        _other -> placeholder
      end

    %{
      name: name,
      value: value,
      from: from_of(input),
      placeholder: placeholder,
      read?: read?,
      required?: parameter != nil and param(parameter, "required") == true,
      type: parameter && param(parameter, "type"),
      hint: parameter && blank_to_nil(param(parameter, "description")),
      stored?: input != nil,
      omit?: is_map(input) and Map.get(input, "omit_empty") == true,
      omit_label: omit_label(parameter)
    }
  end

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)
    selected = selected(settings)
    known? = Enum.any?(assigns.pipelines, &(&1.id == selected))
    reads = callee_inputs(settings, assigns.pipelines)
    declared = Map.new(callee_parameters(settings, assigns.pipelines), &{param_name(&1), &1})
    stored = Map.new(inputs(settings), &{&1["name"], &1})

    fields =
      for name <- input_names(settings, assigns.pipelines),
          assigns.plugin != "for_each" or name not in CallInputs.reserved_for_each() do
        input_field(name, Map.get(stored, name), Map.get(declared, name), name in reads)
      end

    cycle? =
      is_binary(selected) and
        (selected == assigns.pipeline_id or MapSet.member?(assigns.calls_back, selected))

    scope? = Node.inline_scope_kind?(assigns.plugin)
    for_each? = assigns.plugin == "for_each"
    inline? = scope? and inline?(settings)
    hints = LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{})

    assigns =
      assign(assigns,
        selected: selected,
        known?: known?,
        cycle?: cycle?,
        max_depth: Runner.max_call_depth(),
        fields: fields,
        declared?: declares?(settings, assigns.pipelines),
        rows: rows(settings),
        side: side(settings),
        outputs: outputs(assigns),
        for_each?: for_each?,
        async?: assigns.plugin == "async",
        scope?: scope?,
        inline?: inline?,
        input_rows: inputs(settings),
        input_errors:
          input_errors(
            assigns.errors,
            settings,
            inline?,
            Enum.map(fields, & &1.name)
          ),
        source_kinds: [
          {"value", "Text or a template"} | LocationPicker.kinds("source", side(settings))
        ],
        reserved: if(for_each?, do: CallInputs.reserved_for_each(), else: []),
        proxy_users:
          proxy_user_options(assigns.granted_proxy_users, Map.get(settings, "proxy_user_id")),
        selected_user: Map.get(settings, "proxy_user_id"),
        run_timeout_ms: Map.get(settings, "run_timeout_ms"),
        default_run_timeout_ms: Async.default_run_timeout_ms(),
        max_run_timeout_ms: Async.max_run_timeout_ms(),
        when_full: Map.get(settings, "when_full", "fail"),
        max_parallel: Map.get(settings, "max_parallel"),
        record_runs?: Map.get(settings, "record_runs", true) != false,
        picker_settings: %{"source" => each(settings)},
        on_item_error: Map.get(settings, "on_item_error", "stop"),
        on_empty: Map.get(settings, "on_empty", "run"),
        max_items: Map.get(settings, "max_items"),
        default_max_items: ForEach.default_max_items(),
        most_items: ForEach.max_items(),
        location_hints: hints,
        template_suggestions: TemplateSuggestions.encode(hints["template"], assigns.steps_before),
        # A boolean parameter's field offers true and false first.
        boolean_suggestions:
          TemplateSuggestions.encode(
            hints["template"],
            assigns.steps_before,
            TemplateSuggestions.literals("boolean")
          ),
        input_class: @input_class,
        select_class: @select_class
      )

    ~H"""
    <div id={@id} data-step-editor="call" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-2 group-data-[collapsed]/code:hidden">
        <p :if={!@scope?} class="text-xs text-gray-500 dark:text-gray-300">
          Runs the chosen pipeline's steps on this exchange, on the side this step stands on. A called pipeline may hold a Continue or Upstream step; the call skips it. Its host pattern, conditions and priority do not apply to the call; its failures are this step's.
        </p>
        <div
          :if={@scope?}
          id={"#{@prefix}-mode"}
          class="alternera-segmented"
          role="radiogroup"
          aria-label={if(@async?, do: "What the step starts", else: "What the loop runs")}
        >
          <button
            type="button"
            id={"#{@prefix}-mode-pipeline"}
            role="radio"
            aria-checked={to_string(not @inline?)}
            phx-click="set_mode"
            phx-value-mode="pipeline"
            phx-target={@myself}
            class="alternera-segment px-3"
          >
            Pipeline
          </button>
          <button
            type="button"
            id={"#{@prefix}-mode-inline"}
            role="radio"
            aria-checked={to_string(@inline?)}
            phx-click="set_mode"
            phx-value-mode="inline"
            phx-target={@myself}
            class="alternera-segment px-3"
          >
            Inline steps
          </button>
        </div>
        <p :if={@async? and @inline?} class="text-xs text-gray-500 dark:text-gray-300">
          Starts the steps below as a run of their own and goes on at once, without waiting for it. The run reads nothing from around the step but the Inputs, as <code class="font-mono">{input_example()}</code>, and has a request of its own: what it does never reaches this exchange.
        </p>
        <p :if={@async? and not @inline?} class="text-xs text-gray-500 dark:text-gray-300">
          Starts the chosen pipeline as a run of its own and goes on at once, without waiting for it. The run reads the Inputs as
          <code class="font-mono">{input_example()}</code>
          and has a request of its own: what it does never reaches this exchange.
        </p>
        <p :if={@for_each? and @inline?} class="text-xs text-gray-500 dark:text-gray-300">
          Runs the steps below once for every element of an array, one after the other, and collects what each run returns. They read the element as
          <code class="font-mono">{item_example()}</code>
          and its position, from 0, as <code class="font-mono">{index_example()}</code>, and nothing else from around the loop but the Inputs. What a run changes on the message is dropped; only its result comes back.
        </p>
        <p :if={@for_each? and not @inline?} class="text-xs text-gray-500 dark:text-gray-300">
          Runs the chosen pipeline once for every element of an array, one after the other, and collects what each run returns. Each run reads the element as
          <code class="font-mono">{item_example()}</code>
          and its position, from 0, as <code class="font-mono">{index_example()}</code>. What a run changes on the message is dropped; only its result comes back.
        </p>
        <div :if={not @inline?}>
          <div class="flex items-center justify-between gap-2">
            <label
              for={"#{@prefix}-pipeline"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              Pipeline
            </label>
            <%!-- The called pipeline's flow, previewing the exchange this
                 editor previews: a Workbench tab after this one, which
                 stays open, or the flow page with the Workbench off; this
                 one's unsaved changes wait in its draft. --%>
            <.link
              :if={@selected && @known?}
              id={"#{@prefix}-pipeline-edit"}
              navigate={FlowComponents.flow_path(to_string(@selected), @exchange_id)}
              data-workbench-open={FlowComponents.workbench_key(to_string(@selected), @exchange_id)}
              class="inline-flex items-center gap-1 text-xs font-medium text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
            >
              <.icon name="hero-pencil" class="h-3.5 w-3.5" /> Edit
            </.link>
          </div>
          <select
            id={"#{@prefix}-pipeline"}
            name={"#{@prefix}-pipeline"}
            phx-change="change"
            phx-target={@myself}
            class="alternera-input-sm mt-1 w-full"
          >
            <option value="" selected={is_nil(@selected)}>Choose a pipeline...</option>
            <%!-- Private pipelines (`Pipelines.Private`) first: they run only
                 when called, so they are what a Call step is for. --%>
            <%= case target_groups(@pipelines) do %>
              <% {:grouped, private, public} -> %>
                <optgroup label="Private (called only)">
                  <option
                    :for={pipeline <- private}
                    value={pipeline.id}
                    selected={pipeline.id == @selected}
                  >
                    {pipeline.name}
                  </option>
                </optgroup>
                <optgroup label="Matching requests">
                  <option
                    :for={pipeline <- public}
                    value={pipeline.id}
                    selected={pipeline.id == @selected}
                  >
                    {pipeline.name}
                  </option>
                </optgroup>
              <% {:flat, pipelines} -> %>
                <option
                  :for={pipeline <- pipelines}
                  value={pipeline.id}
                  selected={pipeline.id == @selected}
                >
                  {pipeline.name}
                </option>
            <% end %>
            <option
              :if={@selected && not @known? && @selected == @pipeline_id}
              value={@selected}
              selected
            >
              This pipeline
            </option>
            <option
              :if={@selected && not @known? && @selected != @pipeline_id}
              value={@selected}
              selected
            >
              Unknown pipeline {@selected}
            </option>
          </select>
        </div>
        <p
          :if={@pipelines == [] and is_nil(@selected) and not @inline?}
          id={"#{@prefix}-no-pipelines"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          The tenant has no other pipeline to call.
        </p>
        <p
          :if={@cycle?}
          id={"#{@prefix}-cycle"}
          role="note"
          class="flex items-start gap-1 text-xs text-amber-700 dark:text-amber-300"
        >
          <.icon name="hero-arrow-path-rounded-square" class="mt-px h-3.5 w-3.5 shrink-0" />
          <span>
            Calls back into this pipeline, directly or through the pipelines it calls. Cycles are allowed; a request that keeps looping fails with depth_exceeded once calls nest {@max_depth} deep.
          </span>
        </p>
        <LocationPicker.grid :if={@for_each?} id={"#{@prefix}-locations"}>
          <LocationPicker.picker
            prefix={@prefix}
            role="source"
            label="Each"
            error={each_error(@errors)}
            side={@side}
            settings={@picker_settings}
            hints={@location_hints}
            target={@myself}
            input_class={@input_class}
            steps_before={@steps_before}
          />
        </LocationPicker.grid>
        <div :if={@for_each?} class="flex flex-wrap items-end gap-4">
          <div>
            <label
              for={"#{@prefix}-on-item-error"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              If an element fails
            </label>
            <select
              id={"#{@prefix}-on-item-error"}
              name={"#{@prefix}-on-item-error"}
              phx-change="change"
              phx-target={@myself}
              class={@select_class}
            >
              <option value="stop" selected={@on_item_error == "stop"}>Stop and fail the step</option>
              <option value="collect" selected={@on_item_error == "collect"}>
                Go on and collect the errors
              </option>
            </select>
          </div>
          <div>
            <label
              for={"#{@prefix}-on-empty"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              If there are no elements
            </label>
            <select
              id={"#{@prefix}-on-empty"}
              name={"#{@prefix}-on-empty"}
              phx-change="change"
              phx-target={@myself}
              class={@select_class}
            >
              <option value="run" selected={@on_empty == "run"}>Return an empty list</option>
              <option value="skip" selected={@on_empty == "skip"}>Skip the step</option>
              <option value="fail" selected={@on_empty == "fail"}>Fail the step</option>
            </select>
          </div>
          <div>
            <label
              for={"#{@prefix}-max-items"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              At most
            </label>
            <input
              id={"#{@prefix}-max-items"}
              name={"#{@prefix}-max-items"}
              type="number"
              min="1"
              max={@most_items}
              value={@max_items}
              placeholder={@default_max_items}
              phx-change="change"
              phx-target={@myself}
              class="alternera-input-sm w-24"
            />
          </div>
        </div>
        <div :if={@inline?} id={"#{@prefix}-inputs"} class="space-y-1.5">
          <div class="flex items-center justify-between">
            <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">Inputs</span>
            <button
              type="button"
              id={"#{@prefix}-input-add"}
              phx-click="add_input_row"
              phx-target={@myself}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
            >
              <.icon name="hero-plus" class="w-3 h-3" /> Add input
            </button>
          </div>
          <.unplaced_input_errors prefix={@prefix} messages={@input_errors.others} />
          <div
            :for={{row, at} <- Enum.with_index(@input_rows)}
            id={"#{@prefix}-row-#{at}"}
            class="rounded border border-gray-200 dark:border-gray-700 p-2 space-y-1.5"
          >
            <div class="flex items-center gap-2">
              <input
                type="text"
                id={"#{@prefix}-row-#{at}-name"}
                name={"#{@prefix}-row-#{at}-name"}
                value={row["name"]}
                placeholder="Name"
                aria-label={"Input #{at + 1}: name"}
                aria-invalid={name_error(@input_errors.rows[at]) && "true"}
                aria-describedby={
                  name_error(@input_errors.rows[at]) && "#{@prefix}-row-#{at}-name-error"
                }
                autocomplete="off"
                spellcheck="false"
                phx-change="input_row"
                phx-debounce="300"
                phx-target={@myself}
                class={[
                  @input_class,
                  "flex-1 min-w-0 font-mono",
                  name_error(@input_errors.rows[at]) && "alternera-input-error"
                ]}
              />
              <button
                type="button"
                id={"#{@prefix}-row-#{at}-remove"}
                phx-click="remove_input_row"
                phx-value-row={at}
                phx-target={@myself}
                aria-label={"Remove input #{at + 1}"}
                class="ml-auto p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
              >
                <.icon name="hero-trash" class="h-3 w-3" />
              </button>
            </div>
            <p
              :if={name_error(@input_errors.rows[at])}
              id={"#{@prefix}-row-#{at}-name-error"}
              role="alert"
              class="flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
            >
              <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
              {name_error(@input_errors.rows[at])}
            </p>
            <LocationPicker.grid id={"#{@prefix}-row-#{at}-locations"}>
              <LocationPicker.picker
                prefix={"#{@prefix}-row-#{at}"}
                role="source"
                label="From"
                event="input_row"
                error={source_error(@input_errors.rows[at])}
                kinds={@source_kinds}
                side={@side}
                settings={%{"source" => row_source(row)}}
                hints={@location_hints}
                target={@myself}
                input_class={@input_class}
                steps_before={@steps_before}
              />
            </LocationPicker.grid>
            <p
              :if={row["name"] in @reserved and !name_error(@input_errors.rows[at])}
              id={"#{@prefix}-row-#{at}-reserved"}
              class="text-xs text-amber-700 dark:text-amber-300"
            >
              The loop sets {row["name"]} itself: choose another name.
            </p>
          </div>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            The steps read each one as <code class="font-mono">{input_example()}</code>. To pass a variable, add a row that reads it.
          </p>
        </div>
        <div :if={@inline? and not @read_only}>
          <button
            type="button"
            id={"#{@prefix}-make-pipeline"}
            phx-click="make_pipeline"
            phx-target={@myself}
            title={
              if(@async?,
                do: "Save these steps as a private pipeline of the tenant and start it from here",
                else: "Save these steps as a private pipeline of the tenant and call it from here"
              )
            }
            class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
          >
            <.icon name="hero-arrow-up-on-square" class="w-3.5 h-3.5" /> Make it a pipeline
          </button>
        </div>
        <div :if={@selected} id={"#{@prefix}-inputs"} class="space-y-2">
          <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">Inputs</span>
          <.unplaced_input_errors prefix={@prefix} messages={@input_errors.others} />
          <p
            :if={@fields == []}
            id={"#{@prefix}-inputs-empty"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            The pipeline reads no input.
          </p>
          <div
            :for={field <- @fields}
            id={"#{@prefix}-input-#{field.name}-row"}
            class="alternera-field-group space-y-1"
          >
            <label
              for={
                if(field.from,
                  do: "#{@prefix}-input-#{field.name}-loc-source-in",
                  else: "#{@prefix}-input-#{field.name}"
                )
              }
              class="flex items-center gap-1.5 min-w-0 text-xs font-mono text-gray-700 dark:text-gray-300"
            >
              <span class="truncate">{field.name}</span>
              <span
                :if={field.type}
                id={"#{@prefix}-input-#{field.name}-type"}
                class="shrink-0 font-sans text-gray-500 dark:text-gray-400"
              >
                {field.type}
              </span>
              <span
                :if={field.required?}
                id={"#{@prefix}-input-#{field.name}-required"}
                class="alternera-pill alternera-pill-blue shrink-0 px-1 py-0 font-sans text-[10px] font-normal uppercase tracking-wide"
              >
                required
              </span>
            </label>
            <div>
              <%!-- An input read from a place (`from`) shows that place in
                   the picker the inline rows use; its "Text or a template"
                   kind turns it into a template field. --%>
              <LocationPicker.grid
                :if={field.from}
                id={"#{@prefix}-input-#{field.name}-locations"}
              >
                <LocationPicker.picker
                  prefix={"#{@prefix}-input-#{field.name}"}
                  role="source"
                  label="From"
                  event="input_source"
                  error={@input_errors.fields[field.name]}
                  kinds={@source_kinds}
                  side={@side}
                  settings={%{"source" => field.from}}
                  hints={@location_hints}
                  target={@myself}
                  input_class={@input_class}
                  steps_before={@steps_before}
                />
              </LocationPicker.grid>
              <.suggest_input
                :if={!field.from}
                id={"#{@prefix}-input-#{field.name}"}
                name={"#{@prefix}-input-#{field.name}"}
                value={field.value}
                suggestions={
                  if field.type == "boolean",
                    do: @boolean_suggestions,
                    else: @template_suggestions
                }
                mode="template"
                placeholder={field.placeholder}
                spellcheck="false"
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                aria-invalid={@input_errors.fields[field.name] && "true"}
                aria-describedby={
                  @input_errors.fields[field.name] && "#{@prefix}-input-#{field.name}-error"
                }
                class={[
                  @input_class,
                  "font-mono",
                  @input_errors.fields[field.name] && "alternera-input-error"
                ]}
              />
              <p
                :if={!field.from and @input_errors.fields[field.name]}
                id={"#{@prefix}-input-#{field.name}-error"}
                class="mt-0.5 flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
              >
                <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
                {@input_errors.fields[field.name]}
              </p>
              <p
                :if={field.hint}
                id={"#{@prefix}-input-#{field.name}-hint"}
                class="mt-0.5 text-xs text-gray-500 dark:text-gray-300"
              >
                {field.hint}
              </p>
              <p
                :if={not field.read?}
                id={"#{@prefix}-input-#{field.name}-unread"}
                class="mt-0.5 text-xs text-amber-700 dark:text-amber-300"
              >
                {if @declared?,
                  do: "The pipeline declares no parameter of this name: clear it to drop it.",
                  else: "The pipeline does not read this input: clear it to drop it."}
              </p>
              <label
                :if={field.stored?}
                class="mt-0.5 inline-flex items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
                title="When the value comes out empty (such as a query parameter sent as ?lang=), pass nothing instead of empty text, so the called pipeline treats it as not passed."
              >
                <input type="hidden" name={"#{@prefix}-omit-#{field.name}"} value="false" />
                <input
                  type="checkbox"
                  id={"#{@prefix}-input-#{field.name}-omit"}
                  name={"#{@prefix}-omit-#{field.name}"}
                  value="true"
                  checked={field.omit?}
                  phx-change="omit"
                  phx-target={@myself}
                  class="alternera-check"
                /> {field.omit_label}
              </label>
            </div>
          </div>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Values are templates resolved in this exchange, such as <code class="font-mono">{template_example()}</code>; the called pipeline reads them as <code class="font-mono">{input_example()}</code>. A field left empty passes nothing; a value that turns out empty is passed as empty text unless Don't pass when empty is ticked.
          </p>
        </div>

        <div :if={@async?} id={"#{@prefix}-run"} class="space-y-2">
          <div>
            <label
              for={"#{@prefix}-proxy-user"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              Run as
            </label>
            <select
              id={"#{@prefix}-proxy-user"}
              name={"#{@prefix}-proxy-user"}
              phx-change="change"
              phx-target={@myself}
              class={[@select_class, "w-full"]}
            >
              <option value="">The proxy user this exchange signed in as</option>
              {Phoenix.HTML.Form.options_for_select(@proxy_users, @selected_user)}
            </select>
            <p class="mt-0.5 text-xs text-gray-500 dark:text-gray-300">
              An exchange no one signed in to fails the step with no_proxy_user unless a user is chosen here; the list holds the proxy users pipelines may act as.
            </p>
          </div>
          <p id={"#{@prefix}-run-timeout-help"} class="text-xs text-gray-500 dark:text-gray-300">
            Run timeout bounds the run the step starts, apart from this pipeline's deadline; the Timeout under Policy bounds only the step itself, which starts the run and goes on.
          </p>
          <div class="flex flex-wrap items-end gap-4">
            <div>
              <label
                for={"#{@prefix}-run-timeout"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Run timeout (ms)
              </label>
              <input
                id={"#{@prefix}-run-timeout"}
                name={"#{@prefix}-run-timeout"}
                type="number"
                min="1"
                max={@max_run_timeout_ms}
                value={@run_timeout_ms}
                placeholder={@default_run_timeout_ms}
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                class="alternera-input-sm w-28"
              />
            </div>
            <div>
              <label
                for={"#{@prefix}-when-full"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                If no run slot is free
              </label>
              <select
                id={"#{@prefix}-when-full"}
                name={"#{@prefix}-when-full"}
                phx-change="change"
                phx-target={@myself}
                class={@select_class}
              >
                <option value="fail" selected={@when_full != "skip"}>Fail the step</option>
                <option value="skip" selected={@when_full == "skip"}>Skip the step</option>
              </select>
            </div>
            <div>
              <label
                for={"#{@prefix}-max-parallel"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                At most at once
              </label>
              <input
                id={"#{@prefix}-max-parallel"}
                name={"#{@prefix}-max-parallel"}
                type="number"
                min="1"
                value={@max_parallel}
                placeholder="Tenant's limit"
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                class="alternera-input-sm w-32"
              />
            </div>
          </div>
          <div class="flex items-center gap-2">
            <.switch_button
              id={"#{@prefix}-record-runs"}
              checked={@record_runs?}
              aria-label="Record runs"
              phx-click="toggle_record_runs"
              phx-target={@myself}
            />
            <span class="text-xs text-gray-700 dark:text-gray-300">
              Record runs, as exchanges under this one
            </span>
          </div>
        </div>

        <TargetList.list
          :if={!@async?}
          prefix={@prefix}
          rows={@rows}
          outputs={@outputs}
          side={@side}
          errors={@errors}
          hints={@location_hints}
          target={@myself}
          input_class={@input_class}
          select_class={@select_class}
          empty_note={empty_targets_note(@side)}
        />
      </div>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :messages, :list, required: true

  # The input errors no row or field shows, above the inputs.
  defp unplaced_input_errors(assigns) do
    ~H"""
    <p
      :for={{message, at} <- Enum.with_index(@messages)}
      id={"#{@prefix}-inputs-error-#{at}"}
      role="alert"
      class="flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
    >
      <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
      {message}
    </p>
    """
  end

  defp blank_to_nil(text) when is_binary(text) do
    if String.trim(text) == "", do: nil, else: text
  end

  defp blank_to_nil(_other), do: nil

  # The granted proxy users as select options, and a stored one that is
  # no longer granted, named so.
  defp proxy_user_options(granted, selected) do
    options = Enum.map(granted, &{&1.display_name || &1.id, &1.id})

    if is_binary(selected) and not Enum.any?(granted, &(&1.id == selected)),
      do: options ++ [{"Not granted: #{selected}", selected}],
      else: options
  end

  defp template_example, do: "${path}"
  defp input_example, do: "${input.<name>}"
  defp item_example, do: "${input.item}"
  defp index_example, do: "${input.index}"
end
