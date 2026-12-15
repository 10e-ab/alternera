defmodule Alternera.Mcp.PipelineExtract do
  @moduledoc """
  The two refactors that move steps between a pipeline and one it calls,
  as change sets (`Mcp.PipelineChangeSet`) checked, tests and all, before
  anything is saved: "extract function" and "inline function" for
  pipelines (`extract_pipeline`, `inline_pipeline`).

  **Extract** moves a run of sibling steps into a new private pipeline,
  in its Before, and leaves a Call step in their place. A called
  pipeline's variables are its own (`plugins/call/docs/user.md`), so:

    * a variable the steps read and the caller wrote before becomes an
      input: the Call passes `${var.<name>}`, and the steps read
      `${input.<name>}` (`Refs.retarget/4`);
    * an input of the caller the steps read is passed on under its name;
    * a variable the steps write that the caller reads, a step output read
      across the cut, a context value, a path parameter, a script that
      reads a name the analysis cannot follow: refused, saying which,
      since the called pipeline could not give it back.

  The tests' mocks of a Call step among the moved steps move with it (to
  the new pipeline's id).

  **Inline** replaces a Call step with the called pipeline's own steps
  (its Before, its Implementation's steps but a Continue or Upstream, its
  After): what the call ran, in the caller. The inputs the Call passed
  become variables, written by a Set step in front of the steps, which
  read them as variables; an optional input the Call omits gets its
  declared default. A step id the caller already has is prefixed with the
  called pipeline's. Refused when the called pipeline has a Return, inner
  parameters or context reads, when its variables share a name with the
  caller's, or when the caller uses the Call's result. The tests' mocks
  of the Call step go (the steps run now), and the caller's own tests'
  mocks of calls inside the called pipeline move to the caller.
  `delete_callee: true` deletes the called pipeline in the same set, with
  its tests; the set refuses it while another pipeline calls it.
  """

  alias Alternera.ExportImport.PipelineText
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Refs
  alias Alternera.Pipelines.Refs.Walk
  alias Alternera.Testing.PipelineTest

  @pivots ~w(continue upstream)
  @input_name ~r/^[A-Za-z_][A-Za-z0-9_]{0,63}$/

  # -- extract -------------------------------------------------------------------------

  @doc """
  The change set that moves `steps` (ids of sibling steps, in a row) of
  `pipeline` into a new private pipeline `name`, called by a Call step
  `call_step` (default `call-<name>`). `{:ok, %{changes, notes,
  stub_updates}}` or `{:error, message}`.
  """
  @spec plan_extract(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def plan_extract(arguments, context) do
    with {:ok, pipelines} <- read_pipelines(context),
         {:ok, pipeline} <- find(pipelines, arguments[:pipeline]),
         {:ok, name} <- new_name(arguments[:name], pipelines),
         {:ok, ids} <- step_ids(arguments[:steps]),
         lists = lists_of(pipeline),
         {:ok, run} <- sibling_run(lists, ids, pipeline),
         {:ok, call_id} <- call_id(arguments[:call_step], name, lists),
         :ok <- no_pivot(run),
         {:ok, moved, inputs} <- extract_reads(lists, run),
         {:ok, stubs} <- stubs(context) do
      new_id = Ash.UUID.generate()
      call = call_node(call_id, new_id, inputs)
      caller_lists = Walk.update(lists, run.parent, &splice(&1, run.first, run.count, [call]))
      names = names(pipelines) |> Map.put(new_id, name)

      # The tenant goes with it so its text names the clients its moved
      # steps act as; the text carries no tenant, a save sets it.
      extracted =
        pipeline
        |> Map.from_struct()
        |> Map.take([:host_pattern, :tenant_id])
        |> Map.merge(%{
          name: name,
          description: "Steps moved out of #{pipeline.name}",
          private: true,
          before: moved
        })

      moved_ids = run.nodes |> Node.flatten("") |> Enum.map(&Node.id(elem(&1, 0)))
      owner = to_string(pipeline.id)

      stub_updates =
        for %{stub: stub, owner: ^owner} <- stubs,
            stub.step_id in moved_ids,
            do: %{stub: stub, attrs: %{pipeline_id: new_id}}

      {:ok,
       %{
         changes: [
           %{
             pipeline: name,
             id: new_id,
             create: true,
             text: render(extracted, names)
           },
           %{
             pipeline: owner,
             text: render(Map.merge(Map.from_struct(pipeline), caller_lists), names),
             expected_updated_at: pipeline.updated_at
           }
         ],
         stub_updates: stub_updates,
         notes:
           extract_notes(inputs, stub_updates, stubs) ++
             [
               "#{name} is private and holds the steps in its Before; #{pipeline.name} " <>
                 "calls it with #{call_id}."
             ]
       }}
    end
  end

  defp new_name(name, pipelines) when is_binary(name) do
    name = String.trim(name)

    cond do
      name == "" ->
        {:error, "Give name, the new pipeline's name"}

      Enum.any?(pipelines, &(String.downcase(&1.name) == String.downcase(name))) ->
        {:error, "A pipeline named #{name} exists; give another name"}

      true ->
        {:ok, name}
    end
  end

  defp new_name(_name, _pipelines), do: {:error, "Give name, the new pipeline's name"}

  defp step_ids(ids) when is_list(ids) and ids != [] do
    ids = ids |> Enum.map(&to_string/1) |> Enum.map(&String.trim/1)
    {:ok, ids}
  end

  defp step_ids(ids) when is_binary(ids),
    do: ids |> String.split(",", trim: true) |> step_ids()

  defp step_ids(_ids), do: {:error, "Give steps, the ids of the steps to move, in a row"}

  # The nodes `ids` name, siblings in one list and in a row.
  defp sibling_run(lists, ids, pipeline) do
    entries = Walk.nodes(lists)
    found = for id <- ids, entry = Enum.find(entries, &(Node.id(&1.node) == id)), do: entry
    missing = ids -- Enum.map(found, &Node.id(&1.node))
    parents = found |> Enum.map(&Enum.drop(&1.at, -1)) |> Enum.uniq()
    indexes = found |> Enum.map(&List.last(&1.at)) |> Enum.sort()

    cond do
      missing != [] ->
        {:error, "#{pipeline.name} has no step #{Enum.map_join(missing, ", ", &inspect/1)}"}

      length(parents) != 1 ->
        {:error, "The steps are not in one list: give steps that stand side by side"}

      Enum.to_list(hd(indexes)..List.last(indexes)//1) != indexes ->
        {:error, "The steps are not in a row: give every step between the first and the last"}

      true ->
        [parent] = parents
        {:ok, nodes} = Walk.fetch(lists, parent)
        first = hd(indexes)
        count = length(indexes)

        {:ok,
         %{
           parent: parent,
           first: first,
           count: count,
           nodes: Enum.slice(nodes, first, count),
           section: hd(found).section
         }}
    end
  end

  defp call_id(given, name, lists) when given in [nil, ""] do
    base = "call-" <> slug(name)
    {:ok, unique_id(base, all_ids(lists))}
  end

  defp call_id(given, _name, lists) do
    given = String.trim(given)

    if given in all_ids(lists),
      do: {:error, "The pipeline already has a step #{inspect(given)}; give another call_step"},
      else: {:ok, given}
  end

  defp no_pivot(run) do
    case for(
           {%{} = node, _path} <- Node.flatten(run.nodes, ""),
           plugin(node) in @pivots,
           do: node
         ) do
      [] ->
        :ok

      _pivot ->
        {:error, "The steps hold a Continue or Upstream, which a call skips: leave it out"}
    end
  end

  # What the moved steps read and write across the cut: the steps moved,
  # their variable reads made input reads, and the inputs the Call passes.
  defp extract_reads(lists, run) do
    moved = %{before: run.nodes}
    rest = Walk.update(lists, run.parent, &splice(&1, run.first, run.count, []))
    moved_ids = run.nodes |> Node.flatten("") |> Enum.map(&Node.id(elem(&1, 0)))

    var_sites = Refs.sites(moved, :var)
    written = names(var_sites, :write)
    read = names(var_sites, :read)
    rest_reads = for ref <- Refs.sites(rest, :var), ref.role == :read, uniq: true, do: ref.name

    own_inputs =
      for ref <- Refs.sites(moved, :input),
          ref.role == :read,
          ref.form != :call_input,
          uniq: true,
          do: ref.name

    as_inputs = read -- written

    problems =
      Enum.concat([
        unknown_reads(var_sites, "a variable"),
        unknown_reads(Refs.sites(moved, :step), "a step's output"),
        if(nil in own_inputs, do: ["a step reads the pipeline's inputs whole"], else: []),
        written_problems(written, rest_reads),
        step_problems(moved, rest, moved_ids),
        if(Refs.sites(moved, :context) != [], do: ["reads context values"], else: []),
        if(path_read?(run.nodes), do: ["reads path parameters (${path.…})"], else: []),
        input_problems(as_inputs, own_inputs)
      ])

    case problems do
      [] ->
        case retarget_all(moved, as_inputs, :var, :input) do
          {:ok, %{before: nodes}} ->
            {:ok, nodes, Enum.map(as_inputs, &{&1, :var}) ++ Enum.map(own_inputs, &{&1, :input})}

          {:error, message} ->
            {:error, "The steps cannot move: " <> message}
        end

      problems ->
        {:error,
         "The steps cannot move into a pipeline of their own, since a called pipeline's " <>
           "variables and step outputs are its own:\n" <>
           Enum.map_join(problems, "\n", &("- " <> &1))}
    end
  end

  defp names(sites, role),
    do: for(ref <- sites, ref.role == role, is_binary(ref.name), uniq: true, do: ref.name)

  defp written_problems(written, rest_reads) do
    clashes =
      for name <- written,
          name in rest_reads,
          do: "writes variable #{name}, which #{read_after()}"

    if written != [] and nil in rest_reads,
      do:
        clashes ++
          ["writes variables, and a step outside reads variables by a name built at run time"],
      else: clashes
  end

  # Step outputs read across the cut, either way.
  defp step_problems(moved, rest, moved_ids) do
    out =
      for %{name: id} <- Refs.sites(moved, :step),
          is_binary(id),
          id not in moved_ids,
          uniq: true,
          do: "reads the output of step #{id}, which stays: pass it through a variable first"

    back =
      for %{name: id} <- Refs.sites(rest, :step),
          id in moved_ids,
          uniq: true,
          do: "step #{id}'s output is read by a step that stays"

    out ++ back
  end

  defp input_problems(as_inputs, own_inputs) do
    for name <- as_inputs, problem = input_problem(name, own_inputs), do: problem
  end

  defp input_problem(name, own_inputs) do
    cond do
      not Regex.match?(@input_name, name) ->
        "reads variable #{name}, whose name an input cannot have"

      name in own_inputs ->
        "reads both variable #{name} and input #{name}"

      true ->
        nil
    end
  end

  defp read_after, do: "the pipeline reads outside the steps (a call gives back only its result)"

  defp unknown_reads(sites, what) do
    if Enum.any?(sites, &(is_nil(&1.name) and &1.role == :read)),
      do: ["a script reads #{what} by a name the analysis cannot follow"],
      else: []
  end

  defp path_read?(nodes) do
    json = Jason.encode!(nodes)
    String.contains?(json, "${path.") or String.contains?(json, ~s("in":"path"))
  end

  defp retarget_all(term, names, from, to) do
    Enum.reduce_while(names, {:ok, term}, fn name, {:ok, term} ->
      case Refs.retarget(term, from, to, name) do
        {:ok, term, _moved} ->
          {:cont, {:ok, term}}

        {:partial, _term, _moved, left} ->
          places = Enum.map_join(left, ", ", &place/1)
          {:halt, {:error, "#{name} is read where it cannot be rewritten (#{places})"}}
      end
    end)
  end

  defp call_node(call_id, callee_id, inputs) do
    passed =
      for {name, kind} <- inputs do
        %{"name" => name, "value" => "${#{if kind == :var, do: "var", else: "input"}.#{name}}"}
      end

    settings =
      %{"pipeline_id" => callee_id}
      |> then(&if(passed == [], do: &1, else: Map.put(&1, "inputs", passed)))

    %{"id" => call_id, "plugin" => "call", "settings" => settings}
  end

  defp extract_notes(inputs, stub_updates, stubs) do
    vars = for {name, :var} <- inputs, do: name
    own = for {name, :input} <- inputs, do: name

    Enum.concat([
      if(vars == [],
        do: [],
        else: [
          "Variables the steps read are passed as inputs of the same name: " <>
            Enum.join(vars, ", ")
        ]
      ),
      if(own == [],
        do: [],
        else: ["Inputs the steps read are passed on: " <> Enum.join(own, ", ")]
      ),
      moved_stub_note(stub_updates, stubs)
    ])
  end

  defp moved_stub_note([], _stubs), do: []

  defp moved_stub_note(updates, stubs) do
    tests =
      for %{stub: stub} <- updates,
          %{stub: %{id: id}, test: test} <- stubs,
          id == stub.id,
          uniq: true,
          do: test

    ["Test mocks of moved Call steps move with them: " <> Enum.join(tests, ", ")]
  end

  # -- inline --------------------------------------------------------------------------

  @doc """
  The change set that replaces the Call step `step` of `pipeline` with the
  called pipeline's steps, and, with `delete_callee: true`, deletes the
  called pipeline. `{:ok, %{changes, notes, stub_updates, stub_deletes}}`
  or `{:error, message}`.
  """
  @spec plan_inline(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def plan_inline(arguments, context) do
    with {:ok, pipelines} <- read_pipelines(context),
         {:ok, pipeline} <- find(pipelines, arguments[:pipeline]),
         lists = lists_of(pipeline),
         {:ok, call} <- call_entry(lists, arguments[:step], pipeline),
         {:ok, callee} <- callee(call.node, pipelines),
         :ok <- result_unused(call, lists),
         {:ok, steps, renamed} <- callee_steps(callee, lists, call),
         {:ok, steps, set_rows} <- inputs_as_vars(steps, call.node, callee, lists),
         {:ok, stubs} <- stubs(context) do
      set =
        if set_rows == [],
          do: [],
          else: [
            %{
              "id" => unique_id(Node.id(call.node) <> "-inputs", all_ids(lists)),
              "plugin" => "set",
              "settings" => %{"values" => set_rows}
            }
          ]

      parent = Enum.drop(call.at, -1)
      index = List.last(call.at)
      caller_lists = Walk.update(lists, parent, &splice(&1, index, 1, set ++ steps))
      names = names(pipelines)
      owner = to_string(pipeline.id)
      callee_id = to_string(callee.id)
      call_id = Node.id(call.node)

      stub_deletes =
        for %{stub: stub, owner: ^owner} <- stubs, stub.step_id == call_id, do: stub

      stub_updates =
        for %{stub: stub, test_pipeline: ^owner} <- stubs,
            to_string(stub.pipeline_id) == callee_id,
            do: %{
              stub: stub,
              attrs: %{pipeline_id: owner, step_id: Map.get(renamed, stub.step_id, stub.step_id)}
            }

      delete? = arguments[:delete_callee] == true

      changes =
        [
          %{
            pipeline: owner,
            text: render(Map.merge(Map.from_struct(pipeline), caller_lists), names),
            expected_updated_at: pipeline.updated_at
          }
        ] ++ if(delete?, do: [%{pipeline: callee_id, delete: true}], else: [])

      {:ok,
       %{
         changes: changes,
         stub_updates: stub_updates,
         stub_deletes: stub_deletes,
         notes:
           inline_notes(callee, renamed, set_rows, stub_deletes, stub_updates, stubs) ++
             callee_note(callee, delete?, stubs)
       }}
    end
  end

  defp call_entry(_lists, step, _pipeline) when step in [nil, ""],
    do: {:error, "Give step, the id of the Call step to inline"}

  defp call_entry(lists, step, pipeline) do
    step = String.trim(step)

    case Enum.find(Walk.nodes(lists), &(Node.id(&1.node) == step)) do
      nil -> {:error, ~s(#{pipeline.name} has no step "#{step}")}
      %{node: node} = entry -> if plugin(node) == "call", do: {:ok, entry}, else: not_a_call(step)
    end
  end

  defp not_a_call(step), do: {:error, ~s(Step "#{step}" is no Call step)}

  defp callee(node, pipelines) do
    case node |> Walk.fetch_settings() |> Walk.field("pipeline_id") do
      id when is_binary(id) ->
        case Enum.find(pipelines, &(to_string(&1.id) == id)) do
          nil -> {:error, "The Call step calls a pipeline that no longer exists"}
          callee -> {:ok, callee}
        end

      _none ->
        {:error, "The Call step names no pipeline"}
    end
  end

  defp result_unused(call, lists) do
    settings = Walk.fetch_settings(call.node)
    id = Node.id(call.node)

    cond do
      settings |> Walk.field("targets") |> List.wrap() != [] ->
        {:error,
         "The Call step writes its result somewhere (its To rows); inline needs a call " <>
           "whose result nothing uses"}

      Enum.any?(Refs.sites(lists, :step), &(&1.name == id)) ->
        {:error,
         "A step reads the Call step's result (${steps.#{id}…}); inline needs one nothing reads"}

      true ->
        :ok
    end
  end

  # The called pipeline's own steps, with the ids the caller already has
  # prefixed with the called pipeline's name.
  defp callee_steps(callee, caller_lists, call) do
    callee_lists = lists_of(callee)

    steps =
      List.wrap(callee_lists[:before]) ++
        Enum.reject(List.wrap(callee_lists[:implementation]), &(plugin(&1) in @pivots)) ++
        List.wrap(callee_lists[:after])

    problems =
      Enum.concat([
        if(Enum.any?(Node.flatten(steps, ""), &(plugin(elem(&1, 0)) == "return")),
          do: ["it has a Return step"],
          else: []
        ),
        if(Refs.declarations(callee, :inner) != [],
          do: ["it declares inner parameters"],
          else: []
        ),
        if(Refs.sites(%{before: steps}, :context) != [],
          do: ["it reads context values"],
          else: []
        )
      ])

    if problems == [] do
      taken = all_ids(caller_lists) -- [Node.id(call.node)]
      prefix = slug(callee.name)

      {term, renamed} =
        steps
        |> Node.flatten("")
        |> Enum.map(&Node.id(elem(&1, 0)))
        |> Enum.filter(&(&1 in taken))
        |> Enum.reduce({%{before: steps}, %{}}, fn old, {term, renamed} ->
          new = unique_id(prefix <> "-" <> old, taken ++ Map.values(renamed))
          {:ok, term, _sites} = rename_step(term, old, new)
          {term, Map.put(renamed, old, new)}
        end)

      {:ok, term.before, renamed}
    else
      {:error, "#{callee.name} cannot be inlined: " <> Enum.join(problems, "; ")}
    end
  end

  defp rename_step(term, old, new) do
    {term, sites} =
      case Refs.rename(term, :step, old, new) do
        {:ok, term, sites} -> {term, sites}
        {:partial, term, sites, _left} -> {term, sites}
      end

    {:ok, %{before: rename_node_ids(term.before, old, new)}, sites}
  end

  # The inputs the called pipeline reads, made variables: the Set rows
  # that write them from what the Call passes (or the declared default),
  # and the steps reading them as variables.
  defp inputs_as_vars(steps, call_node, callee, caller_lists) do
    term = %{before: steps}

    read =
      for ref <- Refs.sites(term, :input),
          ref.role == :read,
          ref.form != :call_input,
          uniq: true,
          do: ref.name

    callee_vars = term |> Refs.sites(:var) |> Refs.names()
    caller_vars = caller_lists |> Refs.sites(:var) |> Refs.names()
    passed = call_node |> Walk.fetch_settings() |> Walk.field("inputs") |> List.wrap()

    defaults =
      Map.new(Refs.declarations(callee, :input), &{&1.name, declared_default(callee, &1.name)})

    clash = (callee_vars ++ read) |> Enum.filter(&(&1 in caller_vars)) |> Enum.uniq()

    cond do
      nil in read ->
        {:error, "#{callee.name} reads its inputs whole (a script); inline cannot rename them"}

      clash != [] ->
        {:error,
         "#{callee.name}'s variables or inputs share a name with the caller's variables " <>
           "(#{Enum.join(clash, ", ")}): a call keeps them apart, inlined they would mix. " <>
           "Rename them first (rename_in_pipelines, kind var or input)."}

      true ->
        with {:ok, term} <- retarget_all(term, read, :input, :var) do
          rows =
            for name <- read,
                row = set_row(name, passed, defaults),
                row != nil,
                do: row

          {:ok, term.before, rows}
        end
        |> case do
          {:error, message} -> {:error, "#{callee.name}: " <> message}
          ok -> ok
        end
    end
  end

  defp declared_default(callee, name) do
    callee.parameters
    |> List.wrap()
    |> Enum.find(&((&1["name"] || &1[:name]) == name))
    |> case do
      nil -> nil
      parameter -> parameter["default"] || parameter[:default]
    end
  end

  defp set_row(name, passed, defaults) do
    to = %{"in" => "vars", "name" => name}

    case Enum.find(passed, &(Walk.field(&1, "name") == name)) do
      %{} = input ->
        case {Walk.field(input, "from"), Walk.field(input, "value")} do
          {%{} = from, _value} -> %{"to" => to, "from" => from}
          {_from, value} -> %{"to" => to, "value" => value}
        end

      nil ->
        case Map.get(defaults, name) do
          nil -> nil
          default -> %{"to" => to, "value" => default}
        end
    end
  end

  defp inline_notes(callee, renamed, set_rows, stub_deletes, stub_updates, stubs) do
    Enum.concat([
      if(set_rows == [],
        do: [],
        else: [
          "The inputs the Call passed are written to variables of the same name by a Set " <>
            "step first, and #{callee.name}'s steps read them so"
        ]
      ),
      if(renamed == %{},
        do: [],
        else: [
          "Step ids the caller already has are renamed: " <>
            Enum.map_join(renamed, ", ", fn {old, new} -> "#{old} → #{new}" end)
        ]
      ),
      stub_note(stub_deletes, stubs, "Test mocks of the Call step go, since its steps run now: "),
      stub_note(
        Enum.map(stub_updates, & &1.stub),
        stubs,
        "Test mocks of calls inside #{callee.name} now mock the caller's: "
      )
    ])
  end

  defp stub_note([], _stubs, _lead), do: []

  defp stub_note(changed, stubs, lead) do
    ids = MapSet.new(changed, & &1.id)

    tests =
      for %{stub: stub, test: test} <- stubs, MapSet.member?(ids, stub.id), uniq: true, do: test

    [lead <> Enum.join(tests, ", ")]
  end

  defp callee_note(callee, true, stubs) do
    id = to_string(callee.id)
    tests = for %{test_pipeline: ^id, test: test} <- stubs, uniq: true, do: test

    [
      "#{callee.name} is deleted, with its tests" <>
        if(tests == [], do: ".", else: " (#{Enum.join(tests, ", ")}).")
    ]
  end

  defp callee_note(callee, _delete?, _stubs),
    do: [
      "#{callee.name} stays; delete_callee: true deletes it in the same set when nothing " <>
        "else calls it."
    ]

  # -- shared --------------------------------------------------------------------------

  defp find(_pipelines, name) when name in [nil, ""], do: {:error, "Give pipeline (a name or id)"}
  defp find(pipelines, name), do: Explore.find_pipeline(pipelines, name)

  defp lists_of(pipeline), do: Map.new(Flow.keys(), &{&1, Flow.get(pipeline, &1)})

  defp all_ids(lists) do
    lists
    |> Map.values()
    |> Enum.flat_map(&List.wrap/1)
    |> Node.flatten("")
    |> Enum.map(&Node.id(elem(&1, 0)))
    |> Enum.reject(&is_nil/1)
  end

  defp unique_id(base, taken) do
    if base in taken,
      do: Enum.find_value(2..1000, &if("#{base}-#{&1}" not in taken, do: "#{base}-#{&1}")),
      else: base
  end

  defp slug(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "pipeline"
      slug -> slug
    end
  end

  defp plugin(%{} = node), do: Node.step_kind(node)
  defp plugin(_node), do: nil

  defp splice(list, index, count, with),
    do: Enum.take(list, index) ++ with ++ Enum.drop(list, index + count)

  defp rename_node_ids(nodes, old, new) when is_list(nodes),
    do: Enum.map(nodes, &rename_node_id(&1, old, new))

  defp rename_node_ids(other, _old, _new), do: other

  defp rename_node_id(%{} = node, old, new) do
    node = if Map.get(node, "id") == old, do: Map.put(node, "id", new), else: node

    Map.new(node, fn
      {key, value} when is_list(value) -> {key, rename_node_ids(value, old, new)}
      {key, %{} = value} -> {key, rename_node_id(value, old, new)}
      pair -> pair
    end)
  end

  defp rename_node_id(other, _old, _new), do: other

  defp place(%{section: section, node: node, form: form}) when not is_nil(section),
    do: "#{section} #{node} (#{form})"

  defp place(%{form: form, path: path}), do: "#{inspect(path)} (#{form})"

  defp render(fields, names) do
    %Pipeline{}
    |> Map.from_struct()
    |> Map.merge(fields)
    |> PipelineText.render(names)
  end

  defp names(pipelines), do: Map.new(pipelines, &{to_string(&1.id), &1.name})

  # Every test's mocks, with the pipeline each mock's step belongs to
  # (`owner`) and the test's own pipeline.
  defp stubs(context) do
    with {:ok, tests} <-
           Ash.read(PipelineTest, actor: Map.get(context, :actor), tenant: context.tenant),
         {:ok, tests} <- Ash.load(tests, :stubs, tenant: context.tenant, authorize?: false) do
      stubs =
        for test <- tests,
            stub <- List.wrap(test.stubs),
            do: %{
              test: test.name,
              stub: stub,
              owner: to_string(stub.pipeline_id || test.pipeline_id),
              test_pipeline: to_string(test.pipeline_id)
            }

      {:ok, stubs}
    else
      {:error, error} ->
        ErrorLog.log("read the tests' mocks for a refactor", error)
        {:error, "The tests' mocks could not be read"}
    end
  end

  defp read_pipelines(context) do
    Pipeline
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        ErrorLog.log("read the pipelines for a refactor", error)
        {:error, "Could not read the pipelines"}
    end
  end
end
