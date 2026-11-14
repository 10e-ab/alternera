defmodule AlterneraProxy.Mcp.PipelineRename do
  @moduledoc """
  A name renamed across the tenant's pipelines without an editing draft
  (`rename_in_pipelines`): the rename the editor's save-time wizard makes
  (`Editing.RenamePlan`), as a change set (`Mcp.PipelineChangeSet`) that
  is checked, tests and all, before anything is saved.

  The kinds:

    * `store`: every pipeline that reads or writes the store, by its Store
      steps and by a Script's `store.*` calls (`Pipelines.Refs`). The
      values kept under the old name, and its store settings, stay there.
    * `var`: a variable of one pipeline (`pipeline`): variables are a
      pipeline's own.
    * `step`: a step's id in one pipeline (`pipeline`), the places that
      read its output, and the test mocks that answer its call
      (`PipelineTestStub.step_id`), which are saved with it.
    * `step_output`: a key of a step's keyed output (`step`, `output`,
      default `outputs`, a Script's named values) in one pipeline: the
      step's own text, declaration and To rows, and the places that read
      `${steps.<step>.<output>.<key>}` (`Refs.rename/5`, kind
      `:step_output`). Outputs never leave their pipeline.
    * `pipeline`: a pipeline's own name (`name`, the pipeline), and every
      Call and For each step that names it by name (one naming it by id
      needs nothing), and every Script's `pipeline.call("<name>")`
      (`Script.Rename`). Its tests, mocks and executions name it by id.
    * `input`, `inner`, `context`: a parameter or context name that
      `pipeline` declares: the declaration, the pipeline's own reads, and
      the other pipelines the editor's wizard would change
      (`RenamePlan.plan/3`): callers that pass an input, endpoints that
      fill an inner parameter, pipelines inside that read the context.

  A place the rewrite cannot change safely (a script that builds the name,
  or reads the whole `context`) is left as it is and listed under `left`.
  """

  alias AlterneraProxy.Editing.RenamePlan
  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Explore
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Testing.PipelineTest

  @kinds ~w(store var step step_output input inner context pipeline)
  @declared ~w(input inner context)
  @subject_fields [
    :id,
    :name,
    :tenant_id,
    :host_pattern,
    :priority,
    :enabled,
    :private,
    :conditions,
    :parameters,
    :context
  ]

  @doc "The kinds a rename takes."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  The change set renaming `name` of `kind` to `new_name` (in `pipeline`
  for the kinds that need one): `{:ok, %{changes, pipelines, left, notes,
  stub_renames}}`, or `{:error, message}` when the name is not found or
  cannot be renamed.
  """
  @spec plan(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def plan(arguments, context) do
    kind = arguments[:kind]
    old = trim(arguments[:name])
    new = trim(arguments[:new_name])

    with :ok <- valid_kind(kind),
         :ok <- names_given(old, new),
         {:ok, pipelines} <- read_pipelines(context),
         {:ok, scope} <- scope(kind, arguments[:pipeline], pipelines),
         {:ok, renamed} <- rename_kind(kind, old, new, scope, pipelines, context, arguments) do
      names = Map.new(pipelines, &{to_string(&1.id), &1.name})
      by_id = Map.new(pipelines, &{to_string(&1.id), &1})

      case Enum.reject(renamed.pipelines, &(&1.overrides == %{})) do
        [] ->
          {:error,
           ~s(Nothing uses #{kind} "#{old}"#{in_scope(scope)}: there is nothing to rename)}

        changed ->
          {:ok,
           %{
             changes:
               Enum.map(changed, fn entry ->
                 stored = Map.fetch!(by_id, entry.id)

                 %{
                   pipeline: entry.id,
                   text:
                     PipelineText.render(
                       Map.merge(Map.from_struct(stored), entry.overrides),
                       names
                     ),
                   expected_updated_at: stored.updated_at
                 }
               end),
             places:
               Enum.map(changed, fn entry ->
                 %{pipeline: names[entry.id], places: Enum.map(entry.sites, &place/1)}
               end),
             left:
               for(
                 entry <- renamed.pipelines,
                 ref <- entry.left,
                 do: %{pipeline: names[entry.id], place: place(ref), reason: reason(ref)}
               ),
             notes: renamed.notes,
             stub_renames: renamed.stub_renames
           }}
      end
    end
  end

  defp valid_kind(kind) when kind in @kinds, do: :ok

  defp valid_kind(kind),
    do: {:error, "Unknown kind #{inspect(kind)}: one of #{Enum.join(@kinds, ", ")}"}

  defp names_given(old, new) when old in [nil, ""] or new in [nil, ""],
    do: {:error, "Give name (the name now) and new_name"}

  defp names_given(same, same), do: {:error, "new_name is the name it has"}
  defp names_given(_old, _new), do: :ok

  defp trim(text) when is_binary(text), do: String.trim(text)
  defp trim(_other), do: nil

  defp scope("pipeline", _name, _pipelines), do: {:ok, nil}
  defp scope("store", nil, _pipelines), do: {:ok, nil}
  defp scope("store", "", _pipelines), do: {:ok, nil}

  defp scope(kind, blank, _pipelines) when blank in [nil, ""],
    do: {:error, "kind #{kind} needs pipeline: the pipeline that has or declares it"}

  defp scope(_kind, name, pipelines), do: Explore.find_pipeline(pipelines, name)

  defp in_scope(nil), do: " in any pipeline"
  defp in_scope(pipeline), do: " in #{pipeline.name}"

  # -- by kind ------------------------------------------------------------------------

  defp rename_kind("step_output", old, new, pipeline, _pipelines, _context, arguments) do
    step = trim(arguments[:step])
    output = trim(arguments[:output]) || "outputs"

    if step in [nil, ""] do
      {:error, "kind step_output needs step: the id of the step whose output it is"}
    else
      lists = lists_of(pipeline)

      case Refs.rename(lists, :step_output, old, new, scope: {step, output}) do
        {:ok, renamed, sites} ->
          {:ok, single(pipeline, lists_changes(pipeline, renamed), sites, [])}

        {:partial, renamed, sites, left} ->
          {:ok, single(pipeline, lists_changes(pipeline, renamed), sites, left)}
      end
    end
  end

  defp rename_kind(kind, old, new, scope, pipelines, context, _arguments),
    do: rename(kind, old, new, scope, pipelines, context)

  defp single(pipeline, overrides, sites, left),
    do: %{pipelines: [entry(pipeline, overrides, sites, left)], notes: [], stub_renames: []}

  defp rename("pipeline", old, new, nil, pipelines, _context) do
    with {:ok, target} <- Explore.find_pipeline(pipelines, old),
         :ok <- name_free(pipelines, target, new) do
      old = target.name

      callers =
        for pipeline <- pipelines, pipeline.id != target.id do
          {lists, sites, left} = rename_calls(lists_of(pipeline), old, new)
          entry(pipeline, lists_changes(pipeline, lists), sites, left)
        end

      # The pipeline's own calls of itself by name, and its name.
      {own, sites, left} = rename_calls(lists_of(target), old, new)
      own = target |> lists_changes(own) |> Map.put(:name, new)

      {:ok,
       %{
         pipelines: [entry(target, own, sites, left) | callers],
         notes: ["Tests, mocks and executions name the pipeline by id and need no change."],
         stub_renames: []
       }}
    end
  end

  defp rename("store", old, new, nil, pipelines, _context) do
    entries =
      for pipeline <- pipelines do
        {lists, sites, left} = rename_lists(lists_of(pipeline), :store, old, new)
        entry(pipeline, lists_changes(pipeline, lists), sites, left)
      end

    {:ok,
     %{
       pipelines: entries,
       notes: [
         ~s(Values kept in store "#{old}", and its store settings, stay under that name: ) <>
           ~s(store "#{new}" starts empty.)
       ],
       stub_renames: []
     }}
  end

  defp rename("store", old, new, pipeline, pipelines, context) do
    with {:ok, renamed} <- rename("store", old, new, nil, pipelines, context) do
      {:ok,
       %{renamed | pipelines: Enum.filter(renamed.pipelines, &(&1.id == to_string(pipeline.id)))}}
    end
  end

  defp rename("var", old, new, pipeline, _pipelines, _context) do
    {lists, sites, left} = rename_lists(lists_of(pipeline), :var, old, new)

    {:ok,
     %{
       pipelines: [entry(pipeline, lists_changes(pipeline, lists), sites, left)],
       notes: [],
       stub_renames: []
     }}
  end

  defp rename("step", old, new, pipeline, _pipelines, context) do
    lists = lists_of(pipeline)

    ids =
      lists
      |> Map.values()
      |> Enum.flat_map(&List.wrap/1)
      |> Node.flatten("")
      |> Enum.map(&Node.id(elem(&1, 0)))

    cond do
      old not in ids ->
        {:error, ~s(#{pipeline.name} has no step "#{old}")}

      new in ids ->
        {:error, ~s(#{pipeline.name} already has a step "#{new}")}

      true ->
        {renamed, sites, left} = rename_lists(lists, :step, old, new)
        renamed = Map.new(renamed, fn {key, nodes} -> {key, rename_node_ids(nodes, old, new)} end)

        with {:ok, stubs} <- stubs_of(pipeline, old, context) do
          {:ok,
           %{
             pipelines: [entry(pipeline, lists_changes(pipeline, renamed), sites, left)],
             notes: stub_notes(stubs),
             stub_renames: Enum.map(stubs, &%{stub: &1.stub, step_id: new})
           }}
        end
    end
  end

  defp rename(kind, old, new, pipeline, _pipelines, _context) when kind in @declared do
    with {:ok, declared} <- rename_declaration(kind, pipeline, old, new) do
      ref_kind = if kind == "context", do: :context, else: :input
      {own, sites, left} = rename_lists(lists_of(pipeline), ref_kind, old, new)
      overrides = Map.merge(declared, lists_changes(pipeline, own))

      subject =
        pipeline
        |> Map.from_struct()
        |> Map.merge(overrides)
        |> Map.take(@subject_fields ++ Flow.keys())

      case RenamePlan.plan(subject, [{String.to_existing_atom(kind), old, new}]) do
        {:ok, items} ->
          # The plan says what it left in an item's notes (`notes`).
          others =
            for %{id: id, stored: %{renamed: renamed} = part} <- items,
                is_binary(id),
                do: %{id: id, overrides: renamed, sites: Map.get(part, :sites, []), left: []}

          {:ok,
           %{
             pipelines: [entry(pipeline, overrides, sites, left) | others],
             notes: Enum.flat_map(items, &item_notes/1),
             stub_renames: []
           }}

        {:error, error} ->
          ErrorLog.log("plan a rename across pipelines", error)
          {:error, "The other pipelines could not be read"}
      end
    end
  end

  defp item_notes(%{notes: notes, name: name}), do: Enum.map(notes, &"#{name}: #{&1}")
  defp item_notes(_item), do: []

  # -- declarations -------------------------------------------------------------------

  defp rename_declaration("context", pipeline, old, new) do
    entries = List.wrap(pipeline.context)

    with :ok <- declared(entries, old, new, pipeline, "context name", fn _entry -> true end) do
      {:ok, %{context: Enum.map(entries, &rename_entry(&1, old, new))}}
    end
  end

  defp rename_declaration(kind, pipeline, old, new) do
    entries = List.wrap(pipeline.parameters)
    of_kind? = &(Declarations.kind(&1) == kind)

    with :ok <- declared(entries, old, new, pipeline, "#{kind} parameter", of_kind?) do
      {:ok,
       %{
         parameters:
           Enum.map(entries, fn entry ->
             if of_kind?.(entry), do: rename_entry(entry, old, new), else: entry
           end)
       }}
    end
  end

  defp declared(entries, old, new, pipeline, what, keep?) do
    names = for entry <- entries, is_map(entry), keep?.(entry), do: entry_name(entry)

    cond do
      old not in names ->
        {:error, ~s(#{pipeline.name} declares no #{what} "#{old}")}

      new in Enum.map(entries, &entry_name/1) ->
        {:error, ~s(#{pipeline.name} already declares "#{new}")}

      true ->
        :ok
    end
  end

  defp entry_name(%{"name" => name}), do: name
  defp entry_name(%{name: name}), do: name
  defp entry_name(_entry), do: nil

  defp rename_entry(%{"name" => old} = entry, old, new), do: Map.put(entry, "name", new)
  defp rename_entry(%{name: old} = entry, old, new), do: Map.put(entry, :name, new)
  defp rename_entry(entry, _old, _new), do: entry

  # -- pipelines ----------------------------------------------------------------------

  defp name_free(pipelines, target, new) do
    taken =
      Enum.find(
        pipelines,
        &(&1.id != target.id and String.downcase(&1.name) == String.downcase(new))
      )

    if taken,
      do: {:error, ~s(A pipeline is already named "#{taken.name}")},
      else: :ok
  end

  # The Call and For each steps that name `old` by name, and the scripts
  # that call it by name: `{lists, sites, left}` as `rename_lists/4`.
  defp rename_calls(lists, old, new) do
    Enum.reduce(Walk.steps(lists), {lists, [], []}, fn {path, step}, {lists, sites, left} ->
      settings_path = path ++ [Walk.settings_key(step)]
      place = %{section: hd(path), node: Walk.step_id(step), path: path}

      case call_rename(step, old, new) do
        nil ->
          {lists, sites, left}

        {:ok, settings} ->
          {Walk.update(lists, settings_path, fn _ -> settings end),
           [Map.put(place, :form, :call) | sites], left}

        :left ->
          {lists, sites,
           [
             Map.merge(place, %{
               form: :lua,
               certainty: {:uncertain, "a script's call could not be rewritten"}
             })
             | left
           ]}
      end
    end)
  end

  defp call_rename(step, old, new) do
    if Walk.field(step, "plugin") in Node.pipeline_steps(),
      do: call_rename_settings(step, old, new),
      else: script_rename(step, old, new)
  end

  defp call_rename_settings(step, old, new) do
    settings = Walk.fetch_settings(step)

    case Walk.field(settings, "pipeline_id") do
      name when is_binary(name) ->
        if String.trim(name) == old, do: {:ok, Map.put(settings, "pipeline_id", new)}

      _other ->
        nil
    end
  end

  defp script_rename(step, old, new) do
    if old in (StepAnalysis.pipelines_called(step) || []) do
      case StepAnalysis.rename(step, :pipeline, old, new) do
        {:ok, settings} -> {:ok, settings}
        :unknown -> :left
      end
    end
  end

  # -- steps --------------------------------------------------------------------------

  defp rename_node_ids(nodes, old, new) when is_list(nodes),
    do: Enum.map(nodes, &rename_node_id(&1, old, new))

  defp rename_node_ids(other, _old, _new), do: other

  defp rename_node_id(%{} = node, old, new) do
    node =
      if Map.get(node, "id") == old, do: Map.put(node, "id", new), else: node

    Map.new(node, fn
      {key, value} when is_list(value) -> {key, rename_node_ids(value, old, new)}
      {key, %{} = value} -> {key, rename_node_id(value, old, new)}
      pair -> pair
    end)
  end

  defp rename_node_id(other, _old, _new), do: other

  # The mocks that answer the step's call: in the pipeline's own tests, and
  # in the tests of pipelines that reach it through a call.
  defp stubs_of(pipeline, step_id, context) do
    PipelineTest
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, tests} ->
        case Ash.load(tests, :stubs, tenant: context.tenant, authorize?: false) do
          {:ok, tests} ->
            id = to_string(pipeline.id)

            stubs =
              for test <- tests,
                  stub <- List.wrap(test.stubs),
                  stub.step_id == step_id,
                  to_string(stub.pipeline_id || test.pipeline_id) == id,
                  do: %{test: test.name, stub: stub}

            {:ok, stubs}

          {:error, error} ->
            ErrorLog.log("load the mocks of a renamed step", error)
            {:error, "The tests' mocks could not be read"}
        end

      {:error, error} ->
        ErrorLog.log("read the tests of a renamed step", error)
        {:error, "The tests could not be read"}
    end
  end

  defp stub_notes([]), do: []

  defp stub_notes(stubs),
    do: [
      "Test mocks that answer the step are renamed with it: " <>
        Enum.map_join(stubs, ", ", & &1.test)
    ]

  # -- helpers ------------------------------------------------------------------------

  defp lists_of(pipeline), do: Map.new(Flow.keys(), &{&1, Flow.get(pipeline, &1)})

  defp rename_lists(lists, kind, old, new) do
    case Refs.rename(lists, kind, old, new) do
      {:ok, lists, sites} -> {lists, sites, []}
      {:partial, lists, sites, left} -> {lists, sites, left}
    end
  end

  # Only the sections that changed.
  defp lists_changes(pipeline, lists) do
    for {key, nodes} <- lists, nodes != Flow.get(pipeline, key), into: %{}, do: {key, nodes}
  end

  defp entry(pipeline, overrides, sites, left),
    do: %{id: to_string(pipeline.id), overrides: overrides, sites: sites, left: left}

  defp place(%{section: section, node: node, form: form}) when not is_nil(section),
    do: "#{section}/#{node} (#{form})"

  defp place(%{form: form, path: path}), do: "#{inspect(path)} (#{form})"

  defp reason(%{certainty: {:uncertain, reason}}), do: reason
  defp reason(_ref), do: nil

  defp read_pipelines(context) do
    Pipeline
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        ErrorLog.log("read the pipelines to rename in", error)
        {:error, "Could not read the pipelines"}
    end
  end
end
