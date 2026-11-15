defmodule AlterneraProxyWeb.PipelinesLive.Editor.Draft do
  @moduledoc """
  What the pipeline editor's draft says, worked out from the editor's
  state alone: no socket, no database, no calls back into
  `PipelinesLive.Editor`. The editor, its events (`Editor.Events`) and its
  component modules read it here.

    * The steps as save writes them (`stored_sections/1`, with
      `strip_direction/2`), each node's step id and path (`node_info/2`),
      and the settings a step editor gets for its section
      (`editor_settings/3`, a directional plugin's with the section's
      side), with the side a section's steps work on (`side_atom/1`,
      `plugin_side/1`) and the entries traffic would skip in a stored step
      (`stored_skipped/3`).
    * Which steps hold a body and which stream it, per side
      (`side_groups/1`, `node_side/3`, `body_step?/3`, `streaming_cues/1`,
      `step_streaming/2`).
    * The parameter and context declarations as the panels edit and save
      them (`parameter_rows/1`, `stored_parameters/1`, `context_rows/1`,
      `context_names/1`), what the steps read or write that they lack
      (`undeclared_reads/2`, `undeclared_context_writes/2`), whether the
      Implementation is a Continue (`continue?/1`), and the pipeline as
      `Pipelines.Nesting` reads it (`nesting_subject/3`).
    * The sections that open folded (`empty_section_names/1`).

  A plugin that raises while its settings are judged is logged, with the
  editor's prefix, and counts as not streaming or not a body step.
  """

  require Logger

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.ContextRefs
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.StepEditing
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Pipelines.VarRefs
  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  # The direction a step on `side` (`EditorTree.side_of/2`) is prepared
  # with (`Runner.side_direction/2`): On error's take the phase of the
  # error, and their editors show the request's.
  defp side("response"), do: Runner.side_direction(:response, false)
  defp side("answer"), do: Runner.side_direction(:request, true)
  defp side(_request_or_on_error), do: Runner.side_direction(:request, false)

  @doc """
  The message a step on `side` works on: an `answer` step runs on the
  request (the Implementation makes the response before any upstream).
  """
  def side_atom("response"), do: :response
  def side_atom(_request_answer_or_on_error), do: :request

  @doc """
  The side `StepKinds.allowed_in?/2` takes for a step on `side`.
  """
  def plugin_side("answer"), do: "request"
  def plugin_side(side), do: side

  # Whether a plugin's settings take a `direction` the section gives
  # (`directional: true`).
  defp directional?(plugin_id) do
    case StepKinds.fetch(plugin_id) do
      {:ok, plugin} -> Map.get(StepKinds.meta(plugin), :directional, false) == true
      :error -> false
    end
  end

  @doc """
  The settings a step editor gets: a directional plugin's with its
  section's side in `direction`.
  """
  def editor_settings(plugin_id, settings, section) do
    settings = settings || %{}

    if directional?(plugin_id),
      do: Map.put(settings, "direction", side(section)),
      else: settings
  end

  @doc """
  What the editor keeps and saves: the section is the phase, so a
  directional plugin's settings carry no `direction`.
  """
  def strip_direction(plugin_id, settings) do
    if directional?(plugin_id), do: Map.delete(settings, "direction"), else: settings
  end

  @doc """
  A stored step is loaded leniently for traffic (`AlterneraProxy.Plugin`'s
  `load/1`): the entries its plugin cannot use are skipped. Kept with the
  settings they were worked out for, so the note goes once the step is
  edited.
  """
  def stored_skipped(plugin_id, settings, section) do
    with {:ok, plugin} <- StepKinds.fetch(plugin_id),
         # A For each's `"inline"` is the editor's mark of its mode
         # (`EditorTree`), no setting of the step's.
         loaded = Map.delete(editor_settings(plugin_id, settings, section), "inline"),
         {:ok, _opts, skipped} <- plugin.load(loaded) do
      skipped
    else
      _unavailable_or_unusable -> []
    end
  rescue
    error ->
      Logger.warning(
        "PipelinesLive.Editor: the #{plugin_id} plugin could not load a stored step: " <>
          Exception.message(error)
      )

      []
  end

  @doc """
  The tree as save writes it, without the ids save gives.
  """
  def stored_sections(sections), do: EditorTree.to_stored(sections, &strip_direction/2)

  @doc """
  Each node's step id (typed, or the one save gives it) and path.
  """
  def node_info(sections, previous),
    do: EditorTree.info(sections, stored_sections(sections), previous)

  @doc """
  `streaming_cues/1` keyed by the step's effective id rather than its
  node key, for the preview's step rows, which know a step by its id.
  """
  def step_streaming(sections, previous) do
    info = node_info(sections, previous)

    sections
    |> streaming_cues()
    |> Enum.reduce(%{}, fn {key, streams}, acc ->
      case Map.get(info, key) do
        %{id: id} when is_binary(id) -> Map.put_new(acc, id, streams)
        _without -> acc
      end
    end)
  end

  @doc """
  The sections that open folded: those with no steps, so an empty
  On error does not take room from the ones that do something.
  Implementation never folds by default: it says where the response
  comes from, or warns that nothing does.
  """
  def empty_section_names(sections),
    do: MapSet.new(for {name, []} <- sections, name != "implementation", do: name)

  @doc """
  A refused save: a message that names a node ("<section> step <id or
  path>: …", `Pipelines.FlowCheck`) goes to that node, everything
  else to the message above the form.
  The declared parameters as the panel edits them: the stored form
  (`Declarations`), string keys, a default only where one is set.
  """
  def parameter_rows(parameters) when is_list(parameters) do
    for %{} = row <- parameters do
      row = Map.new(row, fn {key, value} -> {to_string(key), value} end)

      base = %{
        "name" => to_string(Map.get(row, "name") || ""),
        "required" => Map.get(row, "required") == true,
        "type" => Map.get(row, "type") || "text",
        "kind" => Map.get(row, "kind") || "input",
        "description" => to_string(Map.get(row, "description") || "")
      }

      base =
        if Map.has_key?(row, "default"),
          do: Map.put(base, "default", Map.get(row, "default")),
          else: base

      # A json parameter's schema: a registry name, or one written in.
      if Map.get(row, "schema") != nil,
        do: Map.put(base, "schema", Map.get(row, "schema")),
        else: base
    end
  end

  def parameter_rows(_parameters), do: []

  @doc """
  The rows as they are saved: a required parameter has no default, and
  only a json one a schema.
  """
  def stored_parameters(rows) when is_list(rows) do
    Enum.map(rows, fn row ->
      row = if row["required"] == true, do: Map.delete(row, "default"), else: row
      if row["type"] == "json", do: row, else: Map.delete(row, "schema")
    end)
  end

  def stored_parameters(_rows), do: []

  @doc """
  The declared context as the panel edits it: the stored form
  (`ContextDeclarations`), string keys, `type` and `description` set.
  """
  def context_rows(context) when is_list(context) do
    for %{} = row <- context do
      row = Map.new(row, fn {key, value} -> {to_string(key), value} end)

      %{
        "name" => to_string(Map.get(row, "name") || ""),
        "type" => Map.get(row, "type") || "text",
        "description" => to_string(Map.get(row, "description") || "")
      }
    end
  end

  def context_rows(_context), do: []

  @doc """
  The context names the steps write (`ContextRefs.write_sites/1`) the
  rows do not declare, once each, in the steps' order.
  """
  def undeclared_context_writes(sections, rows) do
    declared = rows |> ContextDeclarations.names() |> Enum.reject(&(&1 in [nil, ""]))

    sections
    |> stored_sections()
    |> ContextRefs.write_sites()
    |> Enum.map(& &1.name)
    |> Enum.uniq()
    |> Enum.reject(&(&1 in declared))
  end

  @doc """
  The declared context names that can be one, once each, in order.
  """
  def context_names(rows) do
    rows
    |> ContextDeclarations.names()
    |> Enum.filter(&CallInputs.name?/1)
    |> Enum.uniq()
  end

  @doc """
  What a catch's Errors field suggests, as `SuggestInput` takes a list in
  `"list"` mode: `*` (any error) and the error types the proxy raises
  (`Runner.Error.types/0`), each with what it means. A Fail step or a
  plugin may raise any other slug, which the field still takes typed.
  """
  def catch_error_suggestions do
    [%{value: "*", description: "Any error"}] ++
      Enum.map(Runner.Error.types(), &%{value: &1.type, description: &1.description})
  end

  @doc """
  The variables the steps of `term` (a pipeline's lists, or the editor's
  sections) write (`VarRefs.writes/1`: a `target` or To row in `vars`),
  as `NameHints` gives names. A variable only read is left out: save
  refuses a read of one no step of the pipeline writes.
  """
  def var_hints(term), do: term |> VarRefs.writes() |> Enum.map(&{&1, nil})

  @doc """
  The names of the declared parameters (`parameter_rows/1`, either form),
  blank and repeated ones left out.
  """
  def input_names(parameters) do
    parameters
    |> parameter_rows()
    |> Enum.map(&String.trim(&1["name"]))
    |> Enum.filter(&CallInputs.name?/1)
    |> Enum.uniq()
  end

  @doc """
  The inputs the steps read (`CallInputs.refs/1`) the declaration does
  not name, in the steps' order.
  """
  def undeclared_reads(sections, rows) do
    declared = rows |> Declarations.names() |> Enum.reject(&(&1 in [nil, ""]))
    sections |> stored_sections() |> CallInputs.refs() |> Enum.reject(&(&1 in declared))
  end

  @doc """
  Whether the Implementation, as edited, is a Continue: only then does
  the pipeline wrap the ones after it.
  """
  def continue?(sections), do: Flow.pivot_kind(stored_sections(sections)) == :continue

  @doc """
  The pipeline as edited, as `Pipelines.Nesting` reads it: the form's
  match fields, the condition editor's conditions and the sections.
  """
  def nesting_subject(pipeline, stored, form) do
    changeset = form.source

    %{
      id: pipeline.id,
      name: Ecto.Changeset.get_field(changeset, :name),
      host_pattern: Ecto.Changeset.get_field(changeset, :host_pattern),
      priority: Ecto.Changeset.get_field(changeset, :priority),
      enabled: Ecto.Changeset.get_field(changeset, :enabled),
      private: Ecto.Changeset.get_field(changeset, :private) == true,
      conditions: EditorTree.conditions_list(pipeline.conditions),
      parameters: stored_parameters(Map.get(pipeline, :parameters)),
      context: Map.get(pipeline, :context) || []
    }
    |> Map.merge(stored)
  end

  @doc """
  Per enabled body step's node key, whether it streams for its settings
  (`true`) or holds its body (`{:holds, reason}`), judged per side (a
  side streams only when all its body steps do). A side without a
  streaming step gets no cues: holding is the norm, so it is only worth
  saying beside one that streams. Worked out once per render of the step
  list. A plugin that chooses whether to stream
  (`Plugin.Provisional.Editing`) gets its cue whatever its section does; a
  step of one that reads and writes no body runs on the head instead,
  holding nothing, and its cue says that (`:head`).
  """
  def streaming_cues(sections) do
    Enum.reduce(side_groups(sections), %{}, fn {section, group}, acc ->
      cues =
        group
        |> EditorTree.walk()
        |> Enum.flat_map(fn {node, list, _index} ->
          side = node_side(sections, section, list)

          cond do
            node.kind != :step or not EditorTree.enabled?(node) ->
              []

            body_step?(node.plugin, node.settings, side) ->
              [{node.key, step_streams(node.plugin, node.settings, side)}]

            # Its cue says which it does, or that it runs before the body.
            StepEditing.chooses_streaming?(node.plugin) ->
              [{node.key, :head}]

            true ->
              []
          end
        end)

      # A step that chooses always says which it does.
      cues =
        if Enum.any?(cues, fn {_key, streams} -> streams == true end),
          do: cues,
          else: Enum.filter(cues, fn {key, _streams} -> chooses_key?(sections, key) end)

      Map.merge(acc, Map.new(cues))
    end)
  end

  @doc """
  A node's side within its group: the request side's group holds Before
  (`request`) and the own Implementation steps (`answer`) together, as
  they share the request body.
  """
  def node_side(sections, "answer", list),
    do: EditorTree.side_of_list(sections, list) || "answer"

  def node_side(_sections, side, _list), do: side

  @doc """
  The steps by side, `{side, lists}` with `lists` as `EditorTree.walk/1`
  takes them: Before, Implementation (`answer`, or the pivot), After,
  then On error. A side's steps share its body, so the body cues are
  judged per side; the own Implementation steps run on the request body
  Before leaves.
  """
  def side_groups(sections) do
    before = Map.get(sections, "before", [])
    implementation = Map.get(sections, "implementation", [])

    request_groups =
      if EditorTree.pivot_index(sections),
        do: [{"request", %{"before" => before}}],
        else: [{"answer", %{"before" => before, "implementation" => implementation}}]

    request_groups ++
      [
        {"response", %{"after" => Map.get(sections, "after", [])}},
        {"on_error", %{"on_error" => Map.get(sections, "on_error", [])}}
      ]
  end

  defp chooses_key?(sections, key) do
    case EditorTree.find(sections, key) do
      {:ok, %{plugin: plugin}, _list, _index} -> StepEditing.chooses_streaming?(plugin)
      _none -> false
    end
  end

  # A step's `Plugin.streams/2` answer for its settings as they stand, prepared
  # as the editor prepares them (`editor_settings/3`).
  defp step_streams(plugin_id, settings, section) do
    case StepKinds.fetch(plugin_id) do
      {:ok, plugin} ->
        opts =
          case StepKinds.init(
                 plugin,
                 editor_settings(plugin_id, settings, section)
               ) do
            {:ok, opts} -> opts
            {:error, _messages} -> %{}
          end

        case StepKinds.streams(plugin, opts) do
          true -> true
          {:holds, reason} when is_binary(reason) -> {:holds, reason}
        end

      :error ->
        {:holds, "not streamable"}
    end
  rescue
    error ->
      Logger.warning(
        "PipelinesLive.Editor: #{plugin_id}'s streams/2 raised: #{Exception.message(error)}"
      )

      {:holds, "not streamable"}
  end

  @doc """
  The ids of the steps in Before that run on the request head: the enabled
  steps in walk order up to the first that works on the request body
  (`body_step?/3`), after which the rest of Before runs in the request
  body phase. `lists` is a pipeline's stored sections or a stored
  pipeline. A step the pipelines inside this one may not have filled yet
  is one of these (`Pipelines.ConfiguredBy.cut/2`).
  """
  @spec head_step_ids(map()) :: MapSet.t(String.t())
  def head_step_ids(lists) do
    lists
    |> Flow.get(:before)
    |> Node.flatten("before", skip_disabled: true)
    |> Enum.map(&elem(&1, 0))
    |> Enum.filter(&(is_map(&1) and Node.type(&1) == :step and not Node.disabled?(&1)))
    |> Enum.take_while(&(not body_step?(Node.step_kind(&1), Node.settings(&1), "request")))
    |> Enum.map(&Node.id/1)
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  @doc """
  Whether a step of this plugin, with these settings in this section,
  asks for a body phase (`StepKinds.requirements/3`): a
  body step, which holds its side's body.
  """
  def body_step?(plugin_id, settings, section) do
    settings = editor_settings(plugin_id, settings, section)

    with {:ok, plugin} <- StepKinds.fetch(plugin_id),
         {:ok, opts} <- StepKinds.init(plugin, settings) do
      Enum.any?(
        StepKinds.requirements(plugin, opts, StepKinds.extras(plugin, settings)),
        &(&1 in [:request_body, :response_body])
      )
    else
      _ -> false
    end
  rescue
    error ->
      Logger.warning(
        "PipelinesLive.Editor: #{plugin_id}'s requirements raised: #{Exception.message(error)}"
      )

      false
  end
end
