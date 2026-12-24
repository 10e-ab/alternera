defmodule AlterneraWeb.ExportLive.Selection do
  @moduledoc """
  What the Export page (`AlterneraWeb.ExportLive`) has ticked, and
  what that exports. A tick here means "export this", where the import's
  means "leave this out": an export starts from nothing and picks.

  A pipeline a ticked one calls (a Call or For each step, at any depth,
  `Pipelines.CallTargets.called_ids/1`) is exported with it, marked with
  who calls it, since an import resolves a call by the pipeline it
  brings. It can be unticked (`dropped`): the call then finds a pipeline
  of that name on the target, or nothing, which the page says.

  A ticked request brings the pipelines it links to or its flows name
  (`request.pipeline_ids`) the same way, marked with the request
  (`linked_from/2`), and its request type (`request_types/1`). Requests,
  systems, people and specs are ticked one by one (a spec: `%{id:, name:,
  links: [%{kind:, id:, name:}]}`, what it points at, which a tick does
  not bring: `missing_links/2`); what else the tenant holds is
  ticked by group (`groups`: `%{name:, label:, hint:}`, the names
  `ExportController.export_selection/2` reads).

  Pure: the page reads the records and keeps the state. The state keeps
  of each pipeline only what the page shows, its calls and its
  `VariableManifest`, read once in `new/2`, not the whole record.
  """

  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.VariableManifest
  alias AlterneraWeb.Components.PickTree
  alias AlterneraWeb.ImportLive.PipelinePick
  alias AlterneraWeb.ImportLive.RecordPick

  @type t :: map()

  # What the page shows of a pipeline and groups it by.
  @shown_fields [:id, :name, :host_pattern, :labels, :priority, :private, :enabled]

  @doc """
  The state for the tenant's `pipelines`, `tests`, `recipes`, registry
  `schemas` and `api_definitions` (each optional, none by default),
  settings `sections`, and its `requests` (`%{id:, title:, type:, status:,
  pipeline_ids:}`), `systems`, `people` (`%{id:, name:, systems: [%{id:,
  name:}]}`, the systems they have a part in) and `groups` (optional
  too), nothing
  ticked; `opts`: `:pipeline_keys` and `:test_keys`,
  the tenant's default grouping keys for each tree.
  """
  @spec new(map(), keyword()) :: t()
  def new(
        %{pipelines: pipelines, tests: tests, recipes: recipes, sections: sections} = records,
        opts
      ) do
    ids = MapSet.new(pipelines, &id/1)

    %{
      pipelines: Enum.map(pipelines, &Map.take(&1, @shown_fields)),
      manifests: Map.new(pipelines, &{id(&1), VariableManifest.of([&1])}),
      calls:
        Map.new(pipelines, fn pipeline ->
          {id(pipeline), pipeline |> CallTargets.called_ids() |> Enum.filter(&(&1 in ids))}
        end),
      picked: MapSet.new(),
      dropped: MapSet.new(),
      pipeline_view: :tree,
      pipeline_flipped: MapSet.new(),
      pipeline_keys: Keyword.get(opts, :pipeline_keys, []),
      tests: tests,
      tests_picked: MapSet.new(),
      test_view: :tree,
      test_flipped: MapSet.new(),
      test_keys: Keyword.get(opts, :test_keys, []),
      recipes: recipes,
      recipes_picked: MapSet.new(),
      schemas: Map.get(records, :schemas, []),
      schemas_picked: MapSet.new(),
      api_definitions: Map.get(records, :api_definitions, []),
      api_definitions_picked: MapSet.new(),
      sections: sections,
      sections_picked: MapSet.new(),
      requests: Map.get(records, :requests, []),
      requests_picked: MapSet.new(),
      systems: Map.get(records, :systems, []),
      systems_picked: MapSet.new(),
      people: Map.get(records, :people, []),
      people_picked: MapSet.new(),
      specs: Map.get(records, :specs, []),
      specs_picked: MapSet.new(),
      groups: Map.get(records, :groups, []),
      groups_picked: MapSet.new(),
      variable_values: true
    }
  end

  @doc "`state` with all of `what` ticked: `:pipelines`, `:tests` or `:everything`."
  @spec select(t(), :pipelines | :tests | :everything) :: t()
  def select(state, :pipelines),
    do: %{state | picked: MapSet.new(state.pipelines, &id/1), dropped: MapSet.new()}

  def select(state, :tests), do: %{state | tests_picked: MapSet.new(state.tests, &id/1)}

  def select(state, :everything) do
    %{
      (state
       |> select(:pipelines)
       |> select(:tests))
      | recipes_picked: MapSet.new(state.recipes, &id/1),
        schemas_picked: MapSet.new(state.schemas, &id/1),
        api_definitions_picked: MapSet.new(state.api_definitions, &id/1),
        sections_picked: MapSet.new(state.sections),
        requests_picked: MapSet.new(state.requests, &id/1),
        systems_picked: MapSet.new(state.systems, &id/1),
        people_picked: MapSet.new(state.people, &id/1),
        specs_picked: MapSet.new(state.specs, &id/1),
        groups_picked: MapSet.new(state.groups, & &1.name)
    }
  end

  @doc "A record's id as the page keys it."
  @spec id(map()) :: String.t()
  def id(record), do: to_string(record.id)

  # ---- Pipelines -------------------------------------------------------------

  @doc """
  The ids of the pipelines exported: the ticked ones, the ones a ticked
  request links to, and every pipeline they call, at any depth, but the
  ones unticked.
  """
  @spec included(t()) :: MapSet.t()
  def included(state),
    do: reach(MapSet.to_list(state.picked) ++ requested(state), state, MapSet.new())

  # The tenant's pipelines the ticked requests link to.
  defp requested(state) do
    known = Map.keys(state.calls)

    for request <- picked_requests(state),
        id <- request.pipeline_ids,
        id in known,
        uniq: true,
        do: id
  end

  defp picked_requests(state),
    do: Enum.filter(state.requests, &(id(&1) in state.requests_picked))

  @doc """
  Each pipeline exported though it is not ticked, with the titles of the
  ticked requests that link to it.
  """
  @spec linked_from(t(), MapSet.t()) :: %{String.t() => [String.t()]}
  def linked_from(state, included \\ nil) do
    included = included || included(state)

    for request <- picked_requests(state),
        id <- request.pipeline_ids,
        id in included,
        not MapSet.member?(state.picked, id),
        reduce: %{} do
      acc -> Map.update(acc, id, [request.title], &Enum.sort([request.title | &1]))
    end
  end

  @doc "The names of the request types the ticked requests bring, in order."
  @spec request_types(t()) :: [String.t()]
  def request_types(state),
    do: state |> picked_requests() |> Enum.map(& &1.type) |> Enum.uniq() |> Enum.sort()

  @doc """
  `{person, system}` names of each part a ticked person has in a system
  that is not ticked: the import refuses that person unless the target
  has the system.
  """
  @spec missing_systems(t()) :: [{String.t(), String.t()}]
  def missing_systems(state) do
    for person <- state.people,
        id(person) in state.people_picked,
        system <- person.systems,
        to_string(system.id) not in state.systems_picked,
        do: {person.name, system.name}
  end

  @doc """
  `{spec, kind, name}` of each thing a ticked spec points at that is not
  exported (`included`: the exported pipelines): a system, a pipeline or
  an API definition (`kind` in words). The import leaves such a link out
  unless the target has the thing.
  """
  @spec missing_links(t(), MapSet.t()) :: [{String.t(), String.t(), String.t()}]
  def missing_links(state, included \\ nil) do
    included = included || included(state)

    exported = %{
      system: {"system", state.systems_picked},
      pipeline: {"pipeline", included},
      api_definition: {"API definition", state.api_definitions_picked}
    }

    for spec <- state.specs,
        id(spec) in state.specs_picked,
        link <- spec.links,
        {word, picked} = Map.fetch!(exported, link.kind),
        to_string(link.id) not in picked,
        do: {spec.name, word, link.name}
  end

  defp reach([], _state, seen), do: seen

  defp reach([id | rest], state, seen) do
    if MapSet.member?(seen, id) or (MapSet.member?(state.dropped, id) and id not in state.picked),
      do: reach(rest, state, seen),
      else: reach(Map.get(state.calls, id, []) ++ rest, state, MapSet.put(seen, id))
  end

  @doc """
  What the page draws from the ticks, worked out once per change:
  `included/1`, `called_by/2`, `linked_from/2`, `missing_calls/2` and
  `manifest/2`.
  """
  @spec derive(t()) :: %{
          included: MapSet.t(),
          called_by: %{String.t() => [String.t()]},
          linked_from: %{String.t() => [String.t()]},
          missing_calls: [{String.t(), String.t()}],
          manifest: VariableManifest.t()
        }
  def derive(state) do
    included = included(state)

    %{
      included: included,
      called_by: called_by(state, included),
      linked_from: linked_from(state, included),
      missing_calls: missing_calls(state, included),
      manifest: manifest(state, included)
    }
  end

  @doc "Each pipeline exported only because another calls it, with the names of its callers."
  @spec called_by(t(), MapSet.t()) :: %{String.t() => [String.t()]}
  def called_by(state, included \\ nil) do
    included = included || included(state)
    names = names(state)
    callers = callers(state, included)

    # One no pipeline calls is here for a request (`linked_from/2`).
    for id <- included,
        not MapSet.member?(state.picked, id),
        Map.has_key?(callers, id),
        into: %{},
        do: {id, callers |> Map.fetch!(id) |> Enum.map(&names[&1]) |> Enum.sort()}
  end

  # Each included pipeline's included callers, in one pass over the calls.
  defp callers(state, included) do
    for caller <- included, callee <- Map.get(state.calls, caller, []), reduce: %{} do
      acc -> Map.update(acc, callee, [caller], &[caller | &1])
    end
  end

  @doc """
  `{caller, callee}` names of each call an exported pipeline makes to one
  that is not exported because it was unticked.
  """
  @spec missing_calls(t(), MapSet.t()) :: [{String.t(), String.t()}]
  def missing_calls(state, included \\ nil) do
    included = included || included(state)
    names = names(state)

    for caller <- Enum.sort_by(included, &names[&1]),
        callee <- Map.get(state.calls, caller, []),
        not MapSet.member?(included, callee),
        uniq: true,
        do: {names[caller], names[callee]}
  end

  defp names(state), do: Map.new(state.pipelines, &{id(&1), &1.name})

  @doc """
  What the exported pipelines need from the environment (`requires`): the
  manifests `new/2` read of each, merged as `VariableManifest.of/1` would
  read them together, in the tenant's order.
  """
  @spec manifest(t(), MapSet.t()) :: VariableManifest.t()
  def manifest(state, included \\ nil) do
    included = included || included(state)

    manifests =
      for pipeline <- state.pipelines,
          id(pipeline) in included,
          do: Map.fetch!(state.manifests, id(pipeline))

    variables =
      manifests
      |> Enum.flat_map(& &1.variables)
      |> Enum.group_by(&{&1.name, &1.kind})
      |> Enum.map(fn {{name, kind}, entries} ->
        %{name: name, kind: kind, used_in: entries |> Enum.flat_map(& &1.used_in) |> Enum.uniq()}
      end)
      |> Enum.sort_by(&{&1.name, &1.kind})

    %{variables: variables, unseen: manifests |> Enum.flat_map(& &1.unseen) |> Enum.uniq()}
  end

  @doc "The pipelines as a `PickTree`, grouped as the Pipelines tree is by default."
  @spec pipeline_tree(t()) :: [PickTree.tree_node()]
  def pipeline_tree(%{pipeline_view: :list} = state), do: Enum.map(state.pipelines, &{:item, &1})

  def pipeline_tree(state),
    do: PickTree.build(state.pipelines, pipeline_tree_keys(state), &PipelinePick.record_label/2)

  @doc "The keys the pipeline tree groups by."
  @spec pipeline_tree_keys(t()) :: [String.t()]
  def pipeline_tree_keys(state),
    do: PickTree.keys(state.pipeline_keys, state.pipelines, &PipelinePick.record_label/2, "host")

  @doc "The state after ticking or unticking one pipeline."
  @spec toggle_pipeline(t(), String.t()) :: t()
  def toggle_pipeline(state, id) do
    if MapSet.member?(included(state), id),
      do: %{
        state
        | picked: MapSet.delete(state.picked, id),
          dropped: MapSet.put(state.dropped, id)
      },
      else: %{
        state
        | picked: MapSet.put(state.picked, id),
          dropped: MapSet.delete(state.dropped, id)
      }
  end

  @doc "Every pipeline of `ids` ticked, or all unticked when they all are exported."
  @spec toggle_pipelines(t(), [String.t()]) :: t()
  def toggle_pipelines(state, ids) do
    ids = MapSet.new(ids)

    if MapSet.size(ids) > 0 and MapSet.subset?(ids, included(state)),
      do: %{
        state
        | picked: MapSet.difference(state.picked, ids),
          dropped: MapSet.union(state.dropped, ids)
      },
      else: %{
        state
        | picked: MapSet.union(state.picked, ids),
          dropped: MapSet.difference(state.dropped, ids)
      }
  end

  # ---- Tests ---------------------------------------------------------------

  @doc "The exported test records."
  @spec test_records(t()) :: [map()]
  def test_records(state), do: Enum.filter(state.tests, &(id(&1) in state.tests_picked))

  @doc "The tests as a `PickTree`, by the tenant's test keys, else the host."
  @spec test_tree(t()) :: [PickTree.tree_node()]
  def test_tree(%{test_view: :list} = state), do: Enum.map(state.tests, &{:item, &1})
  def test_tree(state), do: PickTree.build(state.tests, test_tree_keys(state), &test_label/2)

  @doc "The keys the test tree groups by."
  @spec test_tree_keys(t()) :: [String.t()]
  def test_tree_keys(state),
    do: PickTree.keys(state.test_keys, state.tests, &test_label/2, "host")

  @doc "A test's value for a grouping key: a label, `host` falling back to its host pattern."
  @spec test_label(map(), String.t()) :: String.t() | nil
  def test_label(test, key), do: PipelinePick.record_label(test, key)

  # ---- Events --------------------------------------------------------------

  @doc "The state after one of the page's tick events; `:error` for one it does not know."
  @spec handle(String.t(), map(), t()) :: {:ok, t()} | :error
  def handle("pick_pipeline", %{"id" => id}, state), do: {:ok, toggle_pipeline(state, id)}

  def handle("pick_pipeline_group", %{"path" => path}, state) do
    case PickTree.find(pipeline_tree(state), path) do
      nil -> {:ok, state}
      group -> {:ok, toggle_pipelines(state, Enum.map(group.items, &id/1))}
    end
  end

  def handle("pick_pipelines_all", _params, state),
    do: {:ok, toggle_pipelines(state, Enum.map(state.pipelines, &id/1))}

  def handle("pipeline_view", %{"view" => view}, state) when view in ~w(tree list),
    do: {:ok, %{state | pipeline_view: String.to_existing_atom(view)}}

  def handle("pipeline_group_toggle", %{"path" => path}, state),
    do: {:ok, %{state | pipeline_flipped: RecordPick.flip(state.pipeline_flipped, path)}}

  def handle("pipeline_groups_open", %{"open" => open}, state),
    do:
      {:ok, %{state | pipeline_flipped: PickTree.flip_all(pipeline_tree(state), open == "true")}}

  def handle("pick_test", %{"id" => id}, state),
    do: {:ok, %{state | tests_picked: RecordPick.flip(state.tests_picked, id)}}

  def handle("pick_test_group", %{"path" => path}, state) do
    case PickTree.find(test_tree(state), path) do
      nil ->
        {:ok, state}

      group ->
        {:ok,
         %{
           state
           | tests_picked: PickTree.flip_group(state.tests_picked, Enum.map(group.items, &id/1))
         }}
    end
  end

  def handle("pick_tests_all", _params, state),
    do:
      {:ok,
       %{
         state
         | tests_picked: PickTree.flip_group(state.tests_picked, Enum.map(state.tests, &id/1))
       }}

  def handle("test_view", %{"view" => view}, state) when view in ~w(tree list),
    do: {:ok, %{state | test_view: String.to_existing_atom(view)}}

  def handle("test_group_toggle", %{"path" => path}, state),
    do: {:ok, %{state | test_flipped: RecordPick.flip(state.test_flipped, path)}}

  def handle("test_groups_open", %{"open" => open}, state),
    do: {:ok, %{state | test_flipped: PickTree.flip_all(test_tree(state), open == "true")}}

  def handle("pick_recipe", %{"id" => id}, state),
    do: {:ok, %{state | recipes_picked: RecordPick.flip(state.recipes_picked, id)}}

  def handle("pick_recipes_all", _params, state),
    do:
      {:ok,
       %{
         state
         | recipes_picked:
             PickTree.flip_group(state.recipes_picked, Enum.map(state.recipes, &id/1))
       }}

  def handle("pick_schema", %{"id" => id}, state),
    do: {:ok, %{state | schemas_picked: RecordPick.flip(state.schemas_picked, id)}}

  def handle("pick_schemas_all", _params, state),
    do:
      {:ok,
       %{
         state
         | schemas_picked:
             PickTree.flip_group(state.schemas_picked, Enum.map(state.schemas, &id/1))
       }}

  def handle("pick_api_definition", %{"id" => id}, state),
    do:
      {:ok, %{state | api_definitions_picked: RecordPick.flip(state.api_definitions_picked, id)}}

  def handle("pick_api_definitions_all", _params, state),
    do:
      {:ok,
       %{
         state
         | api_definitions_picked:
             PickTree.flip_group(
               state.api_definitions_picked,
               Enum.map(state.api_definitions, &id/1)
             )
       }}

  def handle("pick_section", %{"section" => section}, state),
    do: {:ok, %{state | sections_picked: RecordPick.flip(state.sections_picked, section)}}

  def handle("pick_sections_all", _params, state),
    do:
      {:ok,
       %{state | sections_picked: PickTree.flip_group(state.sections_picked, state.sections)}}

  def handle("pick_request", %{"id" => id}, state),
    do: {:ok, %{state | requests_picked: RecordPick.flip(state.requests_picked, id)}}

  def handle("pick_requests_all", _params, state),
    do:
      {:ok,
       %{
         state
         | requests_picked:
             PickTree.flip_group(state.requests_picked, Enum.map(state.requests, &id/1))
       }}

  def handle("pick_system", %{"id" => id}, state),
    do: {:ok, %{state | systems_picked: RecordPick.flip(state.systems_picked, id)}}

  def handle("pick_systems_all", _params, state),
    do:
      {:ok,
       %{
         state
         | systems_picked:
             PickTree.flip_group(state.systems_picked, Enum.map(state.systems, &id/1))
       }}

  def handle("pick_person", %{"id" => id}, state),
    do: {:ok, %{state | people_picked: RecordPick.flip(state.people_picked, id)}}

  def handle("pick_people_all", _params, state),
    do:
      {:ok,
       %{
         state
         | people_picked: PickTree.flip_group(state.people_picked, Enum.map(state.people, &id/1))
       }}

  def handle("pick_spec", %{"id" => id}, state),
    do: {:ok, %{state | specs_picked: RecordPick.flip(state.specs_picked, id)}}

  def handle("pick_specs_all", _params, state),
    do:
      {:ok,
       %{
         state
         | specs_picked: PickTree.flip_group(state.specs_picked, Enum.map(state.specs, &id/1))
       }}

  def handle("pick_group", %{"group" => group}, state),
    do: {:ok, %{state | groups_picked: RecordPick.flip(state.groups_picked, group)}}

  def handle("pick_groups_all", _params, state),
    do:
      {:ok,
       %{
         state
         | groups_picked:
             PickTree.flip_group(state.groups_picked, Enum.map(state.groups, & &1.name))
       }}

  def handle("variable_values", _params, state),
    do: {:ok, %{state | variable_values: not state.variable_values}}

  def handle("select_everything", _params, state), do: {:ok, select(state, :everything)}

  def handle("select_nothing", _params, state) do
    {:ok,
     %{
       state
       | picked: MapSet.new(),
         dropped: MapSet.new(),
         tests_picked: MapSet.new(),
         recipes_picked: MapSet.new(),
         schemas_picked: MapSet.new(),
         api_definitions_picked: MapSet.new(),
         sections_picked: MapSet.new(),
         requests_picked: MapSet.new(),
         systems_picked: MapSet.new(),
         people_picked: MapSet.new(),
         specs_picked: MapSet.new(),
         groups_picked: MapSet.new()
     }}
  end

  def handle(_event, _params, _state), do: :error

  # Every set of ticks.
  @pick_sets ~w(picked tests_picked recipes_picked schemas_picked api_definitions_picked
                sections_picked requests_picked systems_picked people_picked specs_picked
                groups_picked)a

  @doc "Whether anything is ticked to export."
  @spec empty?(t()) :: boolean()
  def empty?(state) do
    Enum.all?(@pick_sets, &(MapSet.size(Map.fetch!(state, &1)) == 0))
  end
end
