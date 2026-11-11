defmodule AlterneraProxy.Pipelines.Explore do
  @moduledoc """
  Find references across a tenant's pipelines and their tests, in one
  call: what an agent would otherwise learn by reading every pipeline
  (`Mcp.PipelineExploreTools`, `find_pipeline_references`). It reads
  pipelines and tests already loaded, and asks the finders the save
  checks and the rename wizard use (`Pipelines.Refs`, `Pipelines.Callers`),
  so a reference the save sees is a reference found here, Lua included.

  A kind and a name give every place that names it; a kind without a name
  gives the overview of every name of that kind with its counts.

    * `pipeline`: its callers (a Call or For each step, or a Script's
      `pipeline.call` with a literal name), with `transitive: true` also
      the pipelines that reach it through others; the pipelines it calls;
      its tests; the tests that mock one of its steps' calls. The overview
      is every pipeline with its callers and what it calls: an unused
      private pipeline is one with no callers.
    * `plugin`: the steps of that plugin (`id` as `list_pipeline_plugins`
      gives it).
    * `store`, `context`, `input`, `inner`, `var`, `step`, `step_output`:
      the places `Pipelines.Refs.sites/2` finds, each with its role (read,
      write, declare), form and certainty; `step` also the step itself and
      the tests that mock its calls. A place that may name any name of the
      kind (a script that reaches a store or a step by a name it builds) is
      listed under `uncertain`, since a change has to look at it too.
    * `secret`: the `{{secret.NAME}}` templates in a step's settings and a
      Script's `tenant.secret("NAME")`.

  Pipelines are the stored rows (or maps with their fields); tests are maps
  `%{id, name, pipeline_id, enabled, stubs: [%{kind, pipeline_id,
  step_id}]}`, so this module reads no test resource itself.
  """

  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Walk

  @ref_kinds ~w(store context input inner var step step_output)
  @kinds ~w(pipeline plugin secret) ++ @ref_kinds

  # `{{secret.NAME}}`, as `HttpUtils` resolves it, and a Script's
  # `tenant.secret("NAME")`.
  @secret_template ~r/\{\{\s*secret\.([A-Za-z0-9_.-]+)\s*\}\}/
  @secret_lua ~r/tenant\.secret\(\s*["']([^"']+)["']\s*\)/

  @default_limit 200

  @type test :: %{
          required(:id) => term(),
          required(:name) => String.t(),
          required(:pipeline_id) => term(),
          optional(:enabled) => boolean(),
          optional(:stubs) => [map()]
        }

  @doc "The kinds `references/5` takes."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  The references of `kind` named `name` (nil for the overview) among
  `pipelines` and `tests`. Options: `:pipeline` (a name or id) keeps the
  places inside that pipeline; `:transitive` (kind `pipeline`); `:role`
  (`read`, `write`, `declare`); `:limit` on the places (default 200).
  """
  @spec references([map()], [test()], String.t(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def references(pipelines, tests, kind, name, opts \\ [])

  def references(_pipelines, _tests, kind, _name, _opts) when kind not in @kinds,
    do: {:error, "Unknown kind #{inspect(kind)}: use one of #{Enum.join(@kinds, ", ")}"}

  def references(pipelines, tests, kind, name, opts) do
    with {:ok, scope} <- scope(pipelines, Keyword.get(opts, :pipeline)) do
      name = blank_to_nil(name)
      do_references(pipelines, tests, kind, name, Keyword.put(opts, :scope, scope))
    end
  end

  # ── pipelines ──────────────────────────────────────────────────────────

  defp do_references(pipelines, tests, "pipeline", nil, opts) do
    graph = call_graph(pipelines)

    rows =
      pipelines
      |> in_scope(opts)
      |> Enum.map(fn pipeline ->
        id = to_string(pipeline.id)

        %{
          pipeline: pipeline.name,
          pipeline_id: id,
          private: Map.get(pipeline, :private) == true,
          enabled: Map.get(pipeline, :enabled) != false,
          callers: graph.callers |> Map.get(id, []) |> names_of(pipelines),
          calls: graph.calls |> Map.get(id, []) |> names_of(pipelines),
          tests: Enum.count(tests, &(to_string(&1.pipeline_id) == id))
        }
      end)
      |> Enum.sort_by(& &1.pipeline)

    {:ok, %{kind: "pipeline", pipelines: rows, count: length(rows)}}
  end

  defp do_references(pipelines, tests, "pipeline", name, opts) do
    with {:ok, target} <- find_pipeline(pipelines, name) do
      id = to_string(target.id)
      graph = call_graph(pipelines)

      result = %{
        kind: "pipeline",
        name: target.name,
        pipeline_id: id,
        private: Map.get(target, :private) == true,
        enabled: Map.get(target, :enabled) != false,
        callers: call_sites(pipelines, target),
        calls: graph.calls |> Map.get(id, []) |> names_of(pipelines),
        tests: tests |> Enum.filter(&(to_string(&1.pipeline_id) == id)) |> Enum.map(&test_row/1),
        mocked_by: mocks(tests, pipelines, &(to_string(&1.pipeline_id) == id))
      }

      result =
        if Keyword.get(opts, :transitive),
          do: Map.put(result, :indirect_callers, indirect_callers(graph, id, pipelines)),
          else: result

      {:ok, result}
    end
  end

  # ── plugins ────────────────────────────────────────────────────────────

  defp do_references(pipelines, _tests, "plugin", nil, opts) do
    rows =
      pipelines
      |> in_scope(opts)
      |> Enum.flat_map(fn pipeline ->
        Enum.map(steps(pipeline), &{Node.step_kind(&1.node), pipeline})
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1).name)
      |> Enum.map(fn {plugin, names} ->
        %{name: plugin, steps: length(names), pipelines: names |> Enum.uniq() |> Enum.sort()}
      end)
      |> Enum.sort_by(& &1.name)

    {:ok, %{kind: "plugin", names: rows, count: length(rows)}}
  end

  defp do_references(pipelines, _tests, "plugin", name, opts) do
    places =
      for pipeline <- in_scope(pipelines, opts),
          entry <- steps(pipeline),
          Node.step_kind(entry.node) == name,
          do: place(pipeline, entry.section, label(entry), "use", "step", :certain)

    {:ok, places_result("plugin", name, places, [], opts)}
  end

  # ── secrets ────────────────────────────────────────────────────────────

  defp do_references(pipelines, _tests, "secret", name, opts) do
    found =
      for pipeline <- in_scope(pipelines, opts),
          entry <- steps(pipeline),
          {secret, form} <- secrets(entry.node),
          is_nil(name) or secret == name,
          do: {secret, place(pipeline, entry.section, label(entry), "read", form, :certain)}

    case name do
      nil -> {:ok, overview("secret", found)}
      name -> {:ok, places_result("secret", name, Enum.map(found, &elem(&1, 1)), [], opts)}
    end
  end

  # ── the kinds Pipelines.Refs finds ─────────────────────────────────────

  defp do_references(pipelines, tests, kind, name, opts) when kind in @ref_kinds do
    atom = String.to_existing_atom(kind)

    sites =
      for pipeline <- in_scope(pipelines, opts),
          ref <- ref_sites(pipeline, atom),
          do: {pipeline, ref}

    {named, nameless} = Enum.split_with(sites, fn {_pipeline, ref} -> is_binary(ref.name) end)

    case name do
      nil ->
        {:ok, overview(kind, Enum.map(named, fn {p, ref} -> {ref.name, ref_place(p, ref)} end))}

      name ->
        places = for {p, ref} <- named, ref.name == name, do: ref_place(p, ref)
        uncertain = Enum.map(nameless, fn {p, ref} -> ref_place(p, ref) end)
        result = places_result(kind, name, places, uncertain, opts)

        {:ok,
         if(kind == "step",
           do: with_step_mocks(result, tests, pipelines, name, opts),
           else: result
         )}
    end
  end

  # ── the call graph ─────────────────────────────────────────────────────

  @doc """
  The tenant's call graph: `callers` and `calls`, each a map from a
  pipeline's id to the ids it is called by or calls, as `Pipelines.Callers`
  decides a call (by id or name, in a Call, a For each or a Script).
  """
  @spec call_graph([map()]) :: %{callers: map(), calls: map()}
  def call_graph(pipelines) do
    # What each step names a pipeline by (its id or its name) to the id,
    # so that each pipeline's steps are read once (a Script's Lua is
    # parsed), not once per pipeline they might call.
    by_target =
      for callee <- pipelines, target <- Callers.targets(callee), into: %{} do
        {target, to_string(callee.id)}
      end

    edges =
      for caller <- pipelines,
          target <- Callers.call_targets(caller),
          callee = Map.get(by_target, target),
          callee not in [nil, to_string(caller.id)],
          uniq: true,
          do: {to_string(caller.id), callee}

    %{
      callers: Enum.group_by(edges, &elem(&1, 1), &elem(&1, 0)),
      calls: Enum.group_by(edges, &elem(&1, 0), &elem(&1, 1))
    }
  end

  @doc """
  The ids of every pipeline that reaches `id` in `graph` (`call_graph/1`),
  directly or through others, nearest first, each once.
  """
  @spec all_callers(%{callers: map()}, String.t()) :: [String.t()]
  def all_callers(graph, id) do
    direct = Map.get(graph.callers, id, [])

    indirect =
      graph
      |> walk_callers(Enum.map(direct, &{&1, []}), MapSet.new([id | direct]), [])
      |> Enum.map(&elem(&1, 0))

    direct ++ indirect
  end

  defp call_sites(pipelines, target) do
    targets = Callers.targets(target)

    for pipeline <- pipelines,
        pipeline.id != target.id,
        entry <- steps(pipeline),
        Callers.calls_step?(entry.node, targets) do
      place(pipeline, entry.section, label(entry), "call", Node.step_kind(entry.node), :certain)
    end
  end

  # Breadth first from `id`'s direct callers: each pipeline that reaches it
  # through one or more others, with the chain it reaches it by (nearest
  # first), once, by its shortest chain.
  defp indirect_callers(graph, id, pipelines) do
    direct = Map.get(graph.callers, id, [])
    seen = MapSet.new([id | direct])
    queue = Enum.map(direct, &{&1, []})

    graph
    |> walk_callers(queue, seen, [])
    |> Enum.map(fn {caller, through} ->
      %{
        pipeline: name_of(caller, pipelines),
        pipeline_id: caller,
        through: through |> Enum.reverse() |> Enum.map(&name_of(&1, pipelines))
      }
    end)
    |> Enum.sort_by(& &1.pipeline)
  end

  defp walk_callers(_graph, [], _seen, acc), do: acc

  defp walk_callers(graph, [{id, through} | queue], seen, acc) do
    new = graph.callers |> Map.get(id, []) |> Enum.reject(&MapSet.member?(seen, &1))
    chain = [id | through]
    found = Enum.map(new, &{&1, chain})

    walk_callers(
      graph,
      queue ++ found,
      Enum.reduce(new, seen, &MapSet.put(&2, &1)),
      acc ++ found
    )
  end

  # ── tests ──────────────────────────────────────────────────────────────

  defp test_row(test),
    do: %{test: test.name, test_id: to_string(test.id), enabled: Map.get(test, :enabled) != false}

  # The tests with a call answer (a mock of a step's call) whose stub
  # `stub?` keeps: the test, the pipeline it belongs to and the step whose
  # call it answers, in the pipeline it is in.
  defp mocks(tests, pipelines, stub?) do
    for test <- tests,
        stub <- Map.get(test, :stubs) || [],
        to_string(stub_kind(stub)) == "call",
        stub?.(stub) do
      %{
        test: test.name,
        test_id: to_string(test.id),
        test_pipeline: name_of(to_string(test.pipeline_id), pipelines),
        step: stub_field(stub, :step_id),
        step_pipeline: name_of(to_string(stub_field(stub, :pipeline_id)), pipelines)
      }
    end
    |> Enum.uniq()
  end

  defp with_step_mocks(result, tests, pipelines, step_id, opts) do
    scope = Keyword.get(opts, :scope)

    Map.put(
      result,
      :mocked_by,
      mocks(tests, pipelines, fn stub ->
        stub_field(stub, :step_id) == step_id and
          (is_nil(scope) or to_string(stub_field(stub, :pipeline_id)) == to_string(scope.id))
      end)
    )
  end

  defp stub_kind(stub), do: stub_field(stub, :kind)
  defp stub_field(stub, key), do: Map.get(stub, key) || Map.get(stub, Atom.to_string(key))

  # ── places ─────────────────────────────────────────────────────────────

  defp ref_sites(pipeline, kind) do
    lists = lists(pipeline)
    found = Refs.sites(lists, kind)

    declared =
      case kind do
        kind when kind in [:input, :inner, :context] -> Refs.declarations(pipeline, kind)
        _other -> []
      end

    defined = if kind == :step, do: step_definitions(pipeline), else: []
    defined ++ declared ++ found
  end

  # A step's own id is where the name of kind `step` is declared.
  defp step_definitions(pipeline) do
    for entry <- Walk.nodes(lists(pipeline)), id = Node.id(entry.node), is_binary(id) do
      %Ref{
        kind: :step,
        name: id,
        section: entry.section,
        node: id,
        path: entry.at,
        form: :declaration,
        role: :declare
      }
    end
  end

  defp ref_place(pipeline, %Ref{} = ref) do
    place(
      pipeline,
      ref.section,
      ref_node(ref),
      to_string(ref.role),
      to_string(ref.form),
      ref.certainty
    )
  end

  defp ref_node(%Ref{node: node}) when is_binary(node), do: node
  defp ref_node(%Ref{node: nil}), do: nil
  defp ref_node(%Ref{node: node}), do: inspect(node)

  defp place(pipeline, section, step, role, form, certainty) do
    %{
      pipeline: pipeline.name,
      pipeline_id: to_string(pipeline.id),
      section: section && to_string(section),
      step: step,
      role: role,
      form: form
    }
    |> with_certainty(certainty)
  end

  defp with_certainty(place, :certain), do: place

  defp with_certainty(place, {:uncertain, reason}),
    do: Map.put(place, :uncertain, to_string(reason))

  defp with_certainty(place, other), do: Map.put(place, :uncertain, inspect(other))

  defp places_result(kind, name, places, uncertain, opts) do
    places = filter_role(places, Keyword.get(opts, :role))
    limit = Keyword.get(opts, :limit) || @default_limit

    %{
      kind: kind,
      name: name,
      pipelines: places |> Enum.map(& &1.pipeline) |> Enum.uniq() |> Enum.sort(),
      places: Enum.take(places, limit),
      count: length(places),
      truncated: length(places) > limit,
      uncertain: Enum.take(uncertain, limit)
    }
  end

  defp filter_role(places, nil), do: places
  defp filter_role(places, role), do: Enum.filter(places, &(&1.role == role))

  # Every name of `kind` with how many places read, write or declare it,
  # and in which pipelines.
  defp overview(kind, named_places) do
    rows =
      named_places
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {name, places} ->
        roles = Enum.frequencies_by(places, & &1.role)

        Map.merge(roles, %{
          name: name,
          pipelines: places |> Enum.map(& &1.pipeline) |> Enum.uniq() |> Enum.sort()
        })
      end)
      |> Enum.sort_by(& &1.name)

    %{kind: kind, names: rows, count: length(rows)}
  end

  # ── secrets ────────────────────────────────────────────────────────────

  defp secrets(%{} = step) do
    for {_path, text} <- Walk.values(step["settings"] || %{}),
        is_binary(text),
        {regex, form} <- [{@secret_template, "template"}, {@secret_lua, "lua"}],
        [_whole, name] <- Regex.scan(regex, text),
        uniq: true,
        do: {name, form}
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp lists(pipeline), do: Map.new(Flow.keys(), &{&1, Flow.get(pipeline, &1)})

  defp steps(pipeline) do
    pipeline |> lists() |> Walk.nodes() |> Enum.filter(&(Node.type(&1.node) == :step))
  end

  defp label(%{node: node, path: path}), do: Node.id(node) || path

  defp scope(_pipelines, nil), do: {:ok, nil}
  defp scope(_pipelines, ""), do: {:ok, nil}
  defp scope(pipelines, name), do: find_pipeline(pipelines, name)

  defp in_scope(pipelines, opts) do
    case Keyword.get(opts, :scope) do
      nil -> pipelines
      scope -> Enum.filter(pipelines, &(&1.id == scope.id))
    end
  end

  @doc """
  The pipeline `name_or_id` names among `pipelines`: by id, else by name
  (ignoring case), or an error that says which names there are.
  """
  @spec find_pipeline([map()], String.t()) :: {:ok, map()} | {:error, String.t()}
  def find_pipeline(pipelines, name_or_id) do
    wanted = String.downcase(String.trim(name_or_id))

    found =
      Enum.find(pipelines, &(to_string(&1.id) == wanted)) ||
        Enum.find(pipelines, &(String.downcase(&1.name || "") == wanted))

    case found do
      nil -> {:error, "No pipeline is named or has the id #{inspect(name_or_id)}"}
      pipeline -> {:ok, pipeline}
    end
  end

  defp names_of(ids, pipelines), do: ids |> Enum.map(&name_of(&1, pipelines)) |> Enum.sort()

  defp name_of(id, pipelines) do
    case Enum.find(pipelines, &(to_string(&1.id) == id)) do
      nil -> id
      pipeline -> pipeline.name
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      name -> name
    end
  end
end
