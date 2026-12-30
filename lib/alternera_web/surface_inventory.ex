defmodule AlterneraWeb.SurfaceInventory do
  @moduledoc """
  What the product offers on each of its three surfaces, read from the
  running code: every Ash resource and action with its JSON:API routes
  (`AlterneraWeb.AshJsonApiRouter`), the MCP tools (`Alternera.Mcp`) and
  LiveViews that reach it, and the plain controller routes under `/api`.
  `mix alternera.surfaces` prints it.

  Routes and tools are exact: they come from the resources' `json_api`
  blocks, the domain's `tools` block and the router. **Reaching** an
  action is worked out from the compiled code (`reach/2`): the calls a
  tool's function or a LiveView's functions make are followed through the
  project's own modules, and a resource's action counts as reached when a
  function on the way makes an Ash call and names both the resource and the
  action (or runs the primary one unnamed), or calls the action's code
  interface; a function that names no resource is taken to work on those
  its module names. A call made through a variable module or a
  behaviour is not followed, so a missing entry is a question and not a
  proof; an entry can also name an action a branch never takes. That is
  enough to find gaps, which a person then reads.
  """

  alias Alternera.Mcp
  alias AlterneraWeb.AshJsonApiRouter

  # Calls followed from a tool or a LiveView. Six reaches the resources
  # behind the operation modules (tool, helper, Library, Writing, resource).
  @depth 6

  # Followed into, they name every resource there is.
  @not_followed [
    Alternera.ExportImport.Exporter,
    Alternera.ExportImport.Importer,
    Alternera.Repo,
    AlterneraWeb.Router
  ]

  @type action_row :: %{
          domain: module(),
          resource: module(),
          action: atom(),
          type: atom(),
          routes: [String.t()],
          tools: [atom()],
          live_views: [module()]
        }

  @doc "The Ash domains whose resources hold product records: all but the MCP one."
  @spec domains() :: [module()]
  def domains, do: Application.fetch_env!(:alternera, :ash_domains) -- [Mcp]

  @doc "The domains `AshJsonApiRouter` serves."
  @spec routed_domains() :: [module()]
  def routed_domains, do: AshJsonApiRouter.domains()

  @doc "Every declared MCP tool: its name, its module and its action's name."
  @spec tools() :: [%{name: atom(), module: module(), action: atom()}]
  def tools do
    for tool <- AshAi.Info.tools(Mcp),
        do: %{name: tool.name, module: tool.resource, action: action_name(tool.action)}
  end

  @doc """
  One row per action of every product resource, without the version
  resources AshPaperTrail generates (their routes are the version routes
  of the resource they belong to).
  """
  @spec actions() :: [action_row()]
  def actions do
    graph = graph()
    by_tool = invert(tools(), & &1.name, &reach(graph, tool_functions(&1)))
    by_view = invert(live_views(), & &1, &reach(graph, module_functions(graph, &1)))

    for domain <- domains(),
        resource <- own_resources(domain),
        action <- Ash.Resource.Info.actions(resource) do
      key = {resource, action.name}

      %{
        domain: domain,
        resource: resource,
        action: action.name,
        type: action.type,
        routes: routes(resource, action.name),
        tools: by_tool |> Map.get(key, []) |> Enum.sort(),
        live_views: by_view |> Map.get(key, []) |> Enum.sort()
      }
    end
  end

  @doc "The resources a domain owns, without the generated version resources."
  @spec own_resources(module()) :: [module()]
  def own_resources(domain) do
    for resource <- Ash.Domain.Info.resources(domain),
        Ash.Resource.Info.domain(resource) == domain,
        resource |> Module.split() |> List.last() != "Version",
        do: resource
  end

  @doc "`GET /tenants/:tenant_id/things` for each JSON:API route of the action."
  @spec routes(module(), atom()) :: [String.t()]
  def routes(resource, action) do
    if Ash.Resource.Info.domain(resource) in routed_domains() and
         AshJsonApi.Resource in Spark.extensions(resource) do
      for route <- AshJsonApi.Resource.Info.routes(resource),
          route.action == action,
          do: "#{route.method |> to_string() |> String.upcase()} #{route.route}"
    else
      []
    end
  end

  @doc "Every route under `/api` a plain controller answers, as `{verb, path, controller, action}`."
  @spec controller_routes() :: [{String.t(), String.t(), module(), atom()}]
  def controller_routes do
    for %{path: "/api" <> _rest = path, plug_opts: action} = route <-
          AlterneraWeb.Router.__routes__(),
        is_atom(action),
        route.verb != :*,
        do: {route.verb |> to_string() |> String.upcase(), path, route.plug, action}
  end

  @doc "The LiveViews the router mounts."
  @spec live_views() :: [module()]
  def live_views do
    for %{metadata: %{phoenix_live_view: {view, _action, _opts, _session}}} <-
          AlterneraWeb.Router.__routes__(),
        uniq: true,
        do: view
  end

  # ---- What a function reaches -------------------------------------------

  # `%{{module, function, arity} => %{calls: [mfa], reaches: [{resource, action}]}}`
  # of every module of the application, from its compiled code.
  defp graph do
    {:ok, modules} = :application.get_key(:alternera, :modules)
    resources = Map.new(all_resources(), &{&1, action_names(&1)})

    modules
    |> Task.async_stream(&functions(&1, resources), timeout: :infinity, ordered: false)
    |> Enum.reduce(%{}, fn {:ok, functions}, acc -> Map.merge(acc, functions) end)
  end

  defp all_resources, do: Enum.flat_map(domains(), &Ash.Domain.Info.resources/1)

  defp action_names(resource),
    do: resource |> Ash.Resource.Info.actions() |> MapSet.new(& &1.name)

  defp functions(module, resources) do
    with path when is_list(path) <- :code.which(module),
         {:ok, {_module, [debug_info: {:debug_info_v1, backend, data}]}} <-
           :beam_lib.chunks(path, [:debug_info]),
         {:ok, %{definitions: definitions}} <-
           backend.debug_info(:elixir_v1, module, data, []) do
      collected =
        for {{name, arity}, _kind, _meta, clauses} <- definitions,
            do: {{module, name, arity}, collect(module, clauses)}

      in_module =
        for {_function, %{atoms: atoms}} <- collected,
            atom <- atoms,
            is_map_key(resources, atom),
            uniq: true,
            do: atom

      Map.new(collected, fn {function, found} ->
        {function, body(found, in_module, resources)}
      end)
    else
      # An Erlang module or one compiled without debug info has nothing to follow.
      _other -> %{}
    end
  end

  defp collect(module, clauses) do
    {_ast, found} =
      Macro.prewalk(
        Enum.map(clauses, fn {_meta, args, guards, body} -> [args, guards, body] end),
        %{calls: MapSet.new(), atoms: MapSet.new()},
        fn node, found -> {node, collect_node(node, module, found)} end
      )

    found
  end

  # `&Module.function/1` and `&function/1`
  defp collect_node({:/, _, [{{:., _, [callee, function]}, _, _}, arity]}, _module, found)
       when is_atom(callee) and is_atom(function) and is_integer(arity),
       do: call(found, {callee, function, arity})

  defp collect_node({:/, _, [{function, _, context}, arity]}, module, found)
       when is_atom(function) and is_atom(context) and is_integer(arity),
       do: call(found, {module, function, arity})

  defp collect_node({{:., _, [callee, function]}, _, args}, _module, found)
       when is_atom(callee) and is_atom(function) and is_list(args),
       do: call(found, {callee, function, length(args)})

  defp collect_node({function, _, args}, module, found)
       when is_atom(function) and is_list(args),
       do: call(found, {module, function, length(args)})

  defp collect_node(atom, _module, found) when is_atom(atom),
    do: %{found | atoms: MapSet.put(found.atoms, atom)}

  defp collect_node(_node, _module, found), do: found

  defp call(found, call), do: %{found | calls: MapSet.put(found.calls, call)}

  # The Ash calls that run a resource's primary action of a type when none
  # is named.
  @primary %{
    read: ~w(read read! read_one read_one! read_first get get! stream! count exists? load load!)a,
    create: ~w(create create! bulk_create bulk_create!)a,
    update: ~w(update update! bulk_update bulk_update!)a,
    destroy: ~w(destroy destroy! bulk_destroy bulk_destroy!)a
  }
  @named ~w(for_read for_create for_update for_destroy for_action)a

  # What a function's Ash calls run: the actions it names, and the primary
  # one of each type it runs without naming one. They are taken to be of the
  # resources the function names, else of those its module names.
  defp body(%{calls: calls, atoms: atoms}, in_module, resources) do
    functions = for {callee, function, _arity} <- calls, ash?(callee), do: function
    here = Enum.filter(atoms, &is_map_key(resources, &1))

    named = if functions == [], do: [], else: named_actions(atoms, here, in_module, resources)

    primary =
      if named != [] or Enum.any?(functions, &(&1 in @named)) do
        []
      else
        for {type, names} <- @primary,
            Enum.any?(functions, &(&1 in names)),
            resource <- if(here == [], do: in_module, else: here),
            action = Ash.Resource.Info.primary_action(resource, type),
            do: {resource, action.name}
      end

    interfaces =
      for {callee, function, _arity} <- calls,
          is_map_key(resources, callee),
          action = interface_action(callee, function),
          do: {callee, action}

    %{calls: MapSet.to_list(calls), reaches: Enum.uniq(named ++ primary ++ interfaces)}
  end

  defp ash?(module), do: module in [Ash, Ash.Changeset, Ash.Query, Ash.ActionInput]

  defp named_actions(atoms, here, in_module, resources) do
    of = fn candidates ->
      for resource <- candidates, atom <- atoms, atom in resources[resource], do: {resource, atom}
    end

    case of.(here) do
      [] -> of.(in_module)
      found -> found
    end
  end

  # The action behind `Resource.name(...)` or `Resource.name!(...)`.
  defp interface_action(resource, function) do
    name = function |> to_string() |> String.trim_trailing("!")

    Enum.find_value(Ash.Resource.Info.interfaces(resource), fn interface ->
      if to_string(interface.name) == name, do: interface.action || interface.name
    end)
  end

  @doc false
  def reach(graph, functions), do: reach(graph, functions, MapSet.new(functions), [], @depth)

  defp reach(_graph, [], _seen, found, _depth), do: Enum.uniq(found)

  defp reach(graph, functions, seen, found, depth) do
    bodies = for function <- functions, body = graph[function], do: body
    found = Enum.flat_map(bodies, & &1.reaches) ++ found

    next =
      for %{calls: calls} <- bodies,
          depth > 0,
          {module, _name, _arity} = call <- calls,
          module not in @not_followed,
          is_map_key(graph, call),
          not MapSet.member?(seen, call),
          uniq: true,
          do: call

    reach(graph, next, MapSet.union(seen, MapSet.new(next)), found, depth - 1)
  end

  defp tool_functions(%{module: module, action: action}),
    do: run_functions(Ash.Resource.Info.action(module, action))

  defp run_functions(action) do
    case action do
      # A module with routes runs its actions through it.
      %{run: {Alternera.Mcp.ToolRun, opts}} ->
        run_functions(%{run: opts[:run]})

      %{run: {_implementation, opts}} when is_list(opts) ->
        case opts[:fun] do
          fun when is_function(fun) ->
            info = Function.info(fun)
            [{info[:module], info[:name], info[:arity]}]

          {mod, name, args} ->
            [{mod, name, length(args) + 2}]

          _none ->
            []
        end

      %{run: {implementation, _opts}} ->
        [{implementation, :run, 3}]

      _action ->
        []
    end
  end

  defp module_functions(graph, module) do
    # A LiveView's own functions and those of the modules under it
    # (`SpecsLive.Show` beside `SpecsLive.Components`).
    for {{owner, _name, _arity} = function, _body} <- graph,
        owner == module or String.starts_with?(to_string(owner), to_string(module) <> "."),
        do: function
  end

  # In this process, not in tasks: `reached` holds the call graph, tens of
  # megabytes, and a task is sent a copy of what its function holds. A send
  # does not yield while it copies, and one per tool and LiveView, back to
  # back, held up the module loads and `:persistent_term` writes of the whole
  # node for seconds: requests in other tests timed out behind them.
  defp invert(items, name, reached) do
    for item <- items, key <- reached.(item), reduce: %{} do
      acc -> Map.update(acc, key, [name.(item)], &[name.(item) | &1])
    end
  end

  defp action_name(%{name: name}), do: name
  defp action_name(name) when is_atom(name), do: name
end
