defmodule AlterneraProxy.Pipelines.Changes.ValidateDeclarations do
  @moduledoc """
  Checks a pipeline's declared parameters (`Pipelines.Declarations`, spec
  059 FR-001, FR-004, FR-005, Q10) on every write that changes them or a
  section, after `Changes.ValidateSections` has normalized the sections:

    * the declaration itself (`Declarations.errors/1`), refused on the
      `parameters` field, and stored normalized;
    * a declaring pipeline's node that reads an input it does not declare
      (an `input` location, `${input.<name>}`, an `input` condition, Lua
      `input.<name>`) is refused on its section,
      `"<section> step <id>: input <name> is not a parameter …"`;
    * warnings, added to the ones `ValidateSections` put in the context
      (`ValidateSections.warnings_key/0`): a declared parameter no step
      reads, and each Call step of another pipeline that omits a required
      input parameter or passes a name not declared (`Pipelines.Callers`).
      A callee's save is never refused for its callers; the caller's own
      save checks its calls (`ValidateSections`).

  Inner parameters (kind `inner`, spec 059 part 2 and Q10), which the
  pipelines inside a wrapper fill with a To row to `{"in": "outer"}`,
  are checked on a write that changes the parameters, a section or the
  match, and on every save of a pipeline that declares any (its endpoints
  change without it):

    * only on a pipeline whose Implementation is a Continue;
    * read only after the Continue (After, On error, a catch around the
      Continue);
    * an After step that writes an inner parameter not on or after one
      that works on the response body (the response head has reached the
      wrappers);
    * against the tenant's other pipelines (`Pipelines.Nesting`): a
      written name some wrapper that matches or may match this one
      declares, else refused; warnings for a wrapper that matches this
      endpoint and has a required inner parameter it does not fill, for
      two wrappers declaring one name as different types, and, on a
      wrapper, for each endpoint that matches it and does not fill a
      required one.

  The checks against the tenant read its other pipelines once per save
  (as the Call checks do), so a save of a wrapper costs one read of the
  tenant's pipelines however many endpoints it has.

  Context (spec 063 FR-020 to FR-024, `Pipelines.ContextDeclarations`,
  `Pipelines.ContextRefs`) is checked on a write that changes it, the
  parameters, a section or the match:

    * the declaration (`ContextDeclarations.errors/1`), refused on the
      `context` field, and stored normalized; a name that is also a
      parameter is refused;
    * a write of a name the pipeline does not declare, a write outside
      Before, a write from a step that reads the request body, and two
      steps writing one name (two branches of one choice may each write
      it) are refused on the writing section;
    * against the tenant's other pipelines: a read of a name no pipeline
      declares is refused, and so is a name a pipeline around or inside
      this one declares too (one owner per name); a read of a name that no
      pipeline around this one, nor around one that calls it, declares
      warns.

  An import is not checked against callers or the tenant's other
  pipelines: they land after it.

  On a write that goes through, the warnings are put on the record's
  metadata (`:warnings`), so a tool that creates or updates a pipeline can
  return them (spec 059 FR-044).
  """
  use Ash.Resource.Change

  require Logger
  require Ash.Query

  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.Changes.ValidateSections
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.ContextRefs
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  # The tenant's other pipelines, once read in this save.
  @others_key :validate_declarations_others

  # What changes which pipelines nest with this one (`Pipelines.Nesting`).
  @match_attributes [:conditions, :host_pattern, :priority, :enabled]

  @impl true
  def change(changeset, _opts, _context) do
    changeset =
      if Enum.any?(
           [:context, :parameters | @match_attributes],
           &Ash.Changeset.changing_attribute?(changeset, &1)
         ) or
           sections_changing?(changeset),
         do: validate_context(changeset),
         else: changeset

    changeset =
      cond do
        Ash.Changeset.changing_attribute?(changeset, :parameters) or
            sections_changing?(changeset) ->
          changeset |> validate() |> validate_wrapper()

        # A wrapper's endpoints change without it: its save always checks
        # them. A change of the match only matters to a pipeline that
        # declares or fills inner parameters (an enable toggle of any
        # other reads nothing).
        inner_parameters(changeset) != [] or
            (Enum.any?(@match_attributes, &Ash.Changeset.changing_attribute?(changeset, &1)) and
               Nesting.outer_fills(lists(changeset)) != []) ->
          validate_wrapper(changeset)

        true ->
          changeset
      end

    Ash.Changeset.after_action(changeset, fn changeset, record ->
      warnings = Map.get(changeset.context, ValidateSections.warnings_key(), [])
      {:ok, Ash.Resource.put_metadata(record, :warnings, warnings)}
    end)
  end

  defp sections_changing?(changeset),
    do: Enum.any?(Flow.keys(), &Ash.Changeset.changing_attribute?(changeset, &1))

  # The parameters as they will stand; `[]` when the record was read
  # without them (a bulk action's select): nothing to check then.
  defp parameters(changeset) do
    case Ash.Changeset.get_attribute(changeset, :parameters) do
      %Ash.NotLoaded{} -> []
      nil -> []
      parameters -> parameters
    end
  end

  defp inner_parameters(changeset) do
    parameters = parameters(changeset)

    if is_list(parameters) and Declarations.errors(parameters) == [],
      do: Declarations.inner_parameters(parameters),
      else: []
  end

  defp validate(changeset) do
    parameters = parameters(changeset)

    case Declarations.errors(parameters) do
      [] ->
        parameters = Declarations.normalize(parameters)

        changeset
        |> Ash.Changeset.force_change_attribute(:parameters, parameters)
        |> check_reads(parameters)
        |> check_schemas(parameters)

      errors ->
        Logger.warning("Pipeline parameters refused: #{Enum.join(errors, "; ")}")

        Enum.reduce(errors, changeset, fn message, acc ->
          Ash.Changeset.add_error(acc, field: :parameters, message: message)
        end)
    end
  end

  # A parameter's schema that names the registry resolves against the
  # tenant's stored schemas, and its default fits what it resolves to
  # (`Declarations` checks a schema written in without a reference itself).
  defp check_schemas(changeset, parameters) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    # An import's preview lends the schemas the same file brings.
    lent = Map.get(changeset.context, ValidateSections.import_schemas_key(), %{})
    lookup = SchemaRegistry.lent_lookup(tenant_id, lent)

    parameters
    |> Enum.flat_map(&schema_errors(&1, lookup))
    |> Enum.reduce(changeset, fn message, acc ->
      Logger.warning("Pipeline parameters refused: #{message}")
      Ash.Changeset.add_error(acc, field: :parameters, message: message)
    end)
  end

  defp schema_errors(parameter, lookup) do
    schema = Declarations.schema_of(parameter)

    if schema != nil and JsonSchema.registry_references(schema) != [] do
      name = parameter["name"]

      with {:ok, resolved} <- Closure.resolve(schema, lookup),
           :ok <- JsonSchema.check(resolved),
           :ok <- default_fits(parameter, resolved) do
        []
      else
        {:error, reason} ->
          ["parameter #{name}: the schema: #{reason}"]

        {:default, errors} ->
          ["parameter #{name}: the default does not match the schema: #{errors}"]
      end
    else
      []
    end
  end

  defp default_fits(%{"default" => default}, schema) do
    with {:ok, value} <- Declarations.convert(default, "json"),
         {:error, errors} <- JsonSchema.validate(schema, value) do
      {:default, JsonSchema.summary(errors, 3)}
    else
      _fits -> :ok
    end
  end

  defp default_fits(_parameter, _schema), do: :ok

  # A pipeline that declares nothing reads any input (056 S4).
  defp check_reads(changeset, []), do: changeset

  defp check_reads(changeset, parameters) do
    declared = Declarations.names(parameters)
    lists = lists(changeset)

    errors =
      for {section, nodes} <- lists,
          {id, names} <- CallInputs.node_refs(nodes, section),
          name <- names,
          name not in declared,
          do:
            {section,
             "#{section} step #{id}: input #{name} is not a parameter of this pipeline " <>
               "(declared: #{Enum.join(declared, ", ")})"}

    case errors do
      [] ->
        warnings =
          unread_warnings(declared, CallInputs.refs(lists)) ++
            caller_warnings(changeset, parameters)

        Enum.each(
          warnings,
          &Logger.warning("Pipeline #{Ash.Changeset.get_attribute(changeset, :name)}: #{&1}")
        )

        Ash.Changeset.put_context(
          changeset,
          ValidateSections.warnings_key(),
          Map.get(changeset.context, ValidateSections.warnings_key(), []) ++ warnings
        )

      errors ->
        Logger.warning("Pipeline steps refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}")

        Enum.reduce(errors, changeset, fn {section, message}, acc ->
          Ash.Changeset.add_error(acc, field: section, message: message)
        end)
    end
  end

  defp lists(changeset) do
    Map.new(Flow.keys(), fn section ->
      nodes =
        case Ash.Changeset.get_attribute(changeset, section) do
          list when is_list(list) -> list
          _none -> []
        end

      {section, nodes}
    end)
  end

  # -- context (spec 063 FR-020 to FR-024) ---------------------------------

  defp declared_context(changeset) do
    case Ash.Changeset.get_attribute(changeset, :context) do
      %Ash.NotLoaded{} -> []
      nil -> []
      context -> context
    end
  end

  defp validate_context(changeset) do
    context = declared_context(changeset)

    case ContextDeclarations.errors(context) do
      [] ->
        context = ContextDeclarations.normalize(context)

        changeset =
          if Ash.Changeset.changing_attribute?(changeset, :context),
            do: Ash.Changeset.force_change_attribute(changeset, :context, context),
            else: changeset

        lists = lists(changeset)
        names = ContextDeclarations.names(context)

        tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

        case shared_with_parameters(names, changeset) ++
               context_write_errors(lists, names, tenant_id) do
          [] ->
            if Map.get(changeset.context, ValidateSections.import_key()) == true,
              do: changeset,
              else: check_context_nesting(changeset, lists, names)

          errors ->
            add_errors(changeset, errors)
        end

      errors ->
        add_errors(changeset, Enum.map(errors, &{:context, &1}))
    end
  end

  # A name is a parameter or context, not both (C3).
  defp shared_with_parameters(names, changeset) do
    parameters =
      case parameters(changeset) do
        list when is_list(list) ->
          if Declarations.errors(list) == [], do: Declarations.names(list), else: []

        _other ->
          []
      end

    for name <- names, name in parameters do
      {:context,
       "context #{name} is also a parameter of this pipeline: a name is one or the other"}
    end
  end

  # Who writes context, where, and how often (C6 to C9): only a name this
  # pipeline declares, from a Before step on the request head, at one
  # place (two branches of one choice are one place: only one runs).
  defp context_write_errors(lists, names, tenant_id) do
    sites = ContextRefs.write_sites(lists)

    # Prepared only when a declared context is written in Before: the
    # preparation reads the tenant's API definitions and schemas.
    body_steps =
      if Enum.any?(sites, &(&1.section == :before and &1.name in names)),
        do: body_steps(:before, Map.get(lists, :before, []), :request_body, tenant_id),
        else: []

    placed =
      for %{name: name, section: section, node: node} <- sites do
        cond do
          name not in names ->
            {section,
             "#{section} step #{node}: writes context #{name}, which this pipeline does not " <>
               "declare (declare it in Context)"}

          section != :before ->
            {section,
             "#{section} step #{node}: writes context #{name}: context is written by a Before " <>
               "step on the request head, before the pipelines inside run"}

          node in body_steps ->
            {section,
             "#{section} step #{node}: writes context #{name} but reads the request body, so it " <>
               "runs after the pipelines inside have started: context is written by a Before " <>
               "step on the request head"}

          true ->
            nil
        end
      end

    twice =
      sites
      |> Enum.group_by(& &1.name)
      |> Enum.flat_map(fn {name, sites} ->
        for {a, i} <- Enum.with_index(sites),
            b <- Enum.drop(sites, i + 1),
            not ContextRefs.exclusive?(a.path, b.path) do
          {b.section,
           "context #{name} is written by step #{a.node} and step #{b.node}: it is written " <>
             "once, by one step (two branches of one choice may each write it)"}
        end
      end)

    Enum.reject(placed, &is_nil/1) ++ twice
  end

  # Against the tenant's other pipelines (C25 to C29): a read of a name no
  # pipeline declares is refused, a name a pipeline around or inside this
  # one declares too is refused (one owner per name), and a read of a name
  # no pipeline around this one or around one that calls it declares
  # warns.
  defp check_context_nesting(changeset, lists, names) do
    reads =
      for {section, nodes} <- lists,
          {id, read} <- ContextRefs.node_reads(nodes, section),
          do: {section, id, read}

    if reads == [] and names == [] do
      changeset
    else
      case tenant_pipelines(changeset) do
        {:ok, others} ->
          changeset = Ash.Changeset.put_context(changeset, @others_key, others)
          me = as_pipeline(changeset, lists)
          declared = Enum.uniq(names ++ Enum.flat_map(others, &Nesting.context_names/1))

          errors =
            for {section, id, read} <- reads,
                name <- read,
                name not in declared do
              {section,
               "#{section} step #{id}: reads context #{name}, which no pipeline of this tenant " <>
                 "declares"}
            end ++ owner_errors(me, names, others)

          if errors == [] do
            provided = provided_context(me, others)

            warnings =
              for name <- ContextRefs.reads(lists), name not in provided do
                "reads context #{name}, which no pipeline around this one (or around a pipeline " <>
                  "that calls it) declares: it reads as missing"
              end

            add_warnings(changeset, warnings)
          else
            add_errors(changeset, errors)
          end

        {:error, _logged} ->
          changeset
      end
    end
  end

  defp owner_errors(_me, [], _others), do: []

  defp owner_errors(me, names, others) do
    around = for row <- Nesting.wrappers(me, others), do: {row, "wraps this pipeline"}
    within = for row <- Nesting.inside(me, others), do: {row, "runs inside this pipeline"}

    for {%{pipeline: other, context: theirs}, where} <- around ++ within,
        name <- names,
        name in theirs do
      {:context,
       "context #{name} is also declared by #{other.name} (#{other.id}), which #{where}: " <>
         "one pipeline owns a name"}
    end
  end

  # The names a pipeline can read: its own, those of the wrappers that may
  # wrap it, and the same for each pipeline that calls it, at any depth.
  defp provided_context(me, others), do: provided_context([me], others, MapSet.new(), [])

  defp provided_context([], _others, _seen, names), do: Enum.uniq(names)

  defp provided_context([pipeline | rest], others, seen, names) do
    key = Map.get(pipeline, :id) || :self

    if MapSet.member?(seen, key) do
      provided_context(rest, others, seen, names)
    else
      own =
        Nesting.context_names(pipeline) ++
          Enum.flat_map(Nesting.wrappers(pipeline, others), & &1.context)

      callers = Callers.callers_in(pipeline, others)
      provided_context(rest ++ callers, others, MapSet.put(seen, key), names ++ own)
    end
  end

  # -- inner parameters (spec 059 part 2, Q10) -----------------------------

  defp validate_wrapper(%{valid?: false} = changeset), do: changeset

  defp validate_wrapper(changeset) do
    wrapper = inner_parameters(changeset)
    lists = lists(changeset)
    continue? = Flow.pivot_kind(lists) == :continue

    errors =
      continue_errors(wrapper, continue?) ++
        read_errors(lists, wrapper, continue?) ++
        timing_errors(lists, Ash.Changeset.get_attribute(changeset, :tenant_id))

    cond do
      errors != [] ->
        add_errors(changeset, errors)

      Map.get(changeset.context, ValidateSections.import_key()) == true ->
        changeset

      true ->
        check_nesting(changeset, lists, wrapper, continue?)
    end
  end

  defp continue_errors([], _continue?), do: []
  defp continue_errors(_wrapper, true), do: []

  defp continue_errors(wrapper, false),
    do: [
      {:parameters,
       "inner parameter(s) #{Enum.join(Declarations.names(wrapper), ", ")}: only a pipeline " <>
         "whose Implementation is a Continue has inner parameters, which the pipelines " <>
         "inside it fill"}
    ]

  # A wrapper reads an inner parameter after its Continue only (After, On
  # error, a catch around the Continue): before it nothing inside has run.
  defp read_errors(_lists, [], _continue?), do: []
  defp read_errors(_lists, _wrapper, false), do: []

  defp read_errors(lists, wrapper, true) do
    names = Declarations.names(wrapper)

    for {section, nodes} <- lists,
        {id, path, read} <- CallInputs.node_refs_at(nodes, section),
        early = Enum.filter(read, &(&1 in names)),
        early != [],
        not CallInputs.after_continue?(section, path) do
      {section,
       "#{section} step #{id}: reads inner parameter #{Enum.join(early, ", ")} before the " <>
         "pipelines inside have run: it is read once they have answered, in After, On " <>
         "error, or a catch around the Continue"}
    end
  end

  # An inner parameter must be written before the response head reaches
  # the wrappers: not by an After step that works on the response body,
  # nor by one after such a step.
  defp timing_errors(lists, tenant_id) do
    after_nodes = Map.get(lists, :after, [])
    writers = Nesting.outer_writes(after_nodes, :after)

    if writers == [] do
      []
    else
      body_ids = body_steps(:after, after_nodes, :response_body, tenant_id)
      order = after_nodes |> Node.steps_in() |> Enum.map(& &1["id"])
      first = Enum.find_index(order, &(&1 in body_ids))

      for {id, names} <- writers,
          first != nil,
          (Enum.find_index(order, &(&1 == id)) || -1) >= first do
        {:after,
         "after step #{id}: writes inner parameter #{Enum.join(names, ", ")} after the " <>
           "response head has reached the wrappers (this or an earlier After step works on the " <>
           "response body); write it before the body is read"}
      end
    end
  end

  # The ids of a section's steps that run in a body phase (`need`:
  # `:request_body`, `:response_body`), as prepared (`Runner.prepare/2`: a
  # step's `needs`) for the pipeline's tenant: a step that names an API
  # definition or a registry schema has no phases until it is read.
  defp body_steps(section, nodes, need, tenant_id) do
    %{section => nodes}
    |> Runner.prepare(%{tenant_id: tenant_id, schemas: :newest})
    |> collect_body_steps(need)
  end

  defp collect_body_steps(%{needs: needs, id: id} = step, need) when is_list(needs) do
    own = if need in needs, do: [id], else: []
    own ++ collect_body_steps(Map.drop(step, [:needs, :id]), need)
  end

  defp collect_body_steps(%{} = map, need) when not is_struct(map),
    do: map |> Map.values() |> Enum.flat_map(&collect_body_steps(&1, need))

  defp collect_body_steps(list, need) when is_list(list),
    do: Enum.flat_map(list, &collect_body_steps(&1, need))

  defp collect_body_steps(_other, _need), do: []

  # Against the tenant's other pipelines: a written name some wrapper
  # around this one declares (else refused), and the warnings.
  defp check_nesting(changeset, lists, wrapper, continue?) do
    case tenant_pipelines(changeset) do
      {:ok, others} ->
        me = as_pipeline(changeset, lists)
        wrappers = Nesting.wrappers(me, others)

        declared =
          wrappers |> Enum.flat_map(&Declarations.names(&1.parameters)) |> Enum.uniq()

        errors =
          for {section, nodes} <- lists,
              {id, names} <- Nesting.outer_writes(nodes, section),
              name <- names,
              name not in declared do
            {section,
             "#{section} step #{id}: no pipeline that may wrap this one has an inner " <>
               "parameter #{name}, so nothing reads it"}
          end

        if errors == [] do
          warnings =
            endpoint_warnings(me, wrappers) ++
              type_warnings(me, wrappers) ++
              if(continue? and wrapper != [], do: wrapper_warnings(me, wrapper, others), else: [])

          add_warnings(changeset, warnings)
        else
          add_errors(changeset, errors)
        end

      {:error, _logged} ->
        changeset
    end
  end

  # This one is an endpoint inside a wrapper that matches it and has a
  # required inner parameter it does not fill.
  defp endpoint_warnings(me, wrappers) do
    if Nesting.endpoint?(me) do
      fills = Nesting.outer_fills(me)

      for %{class: :matches, pipeline: wrapper, parameters: parameters} <- wrappers,
          name <- Declarations.required(parameters),
          name not in fills do
        "#{wrapper.name} (#{wrapper.id}) has a required inner parameter #{name}, and this " <>
          "pipeline does not fill it: it reads as missing there"
      end
    else
      []
    end
  end

  # Two wrappers around this one declare a name it fills as different types.
  defp type_warnings(me, wrappers) do
    for name <- Nesting.outer_fills(me),
        typed =
          for(
            %{pipeline: wrapper, parameters: parameters} <- wrappers,
            entry <- parameters,
            entry["name"] == name,
            do: {entry["type"] || "text", wrapper.name}
          ),
        typed |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() > 1 do
      "inner parameter #{name} is declared " <>
        Enum.map_join(typed, " and ", fn {type, wrapper} -> "as #{type} by #{wrapper}" end)
    end
  end

  # Endpoints that match this wrapper and do not fill a required wrapper
  # parameter.
  defp wrapper_warnings(me, wrapper, others) do
    required = Declarations.required(wrapper)

    for %{class: :matches, pipeline: endpoint, outer_fills: fills} <- Nesting.inner(me, others),
        name <- required,
        name not in fills do
      "#{endpoint.name} (#{endpoint.id}) matches this pipeline and does not fill inner " <>
        "parameter #{name}: it reads as missing when that pipeline answers"
    end
  end

  defp as_pipeline(changeset, lists) do
    lists
    |> Map.merge(%{
      id: Ash.Changeset.get_attribute(changeset, :id),
      name: Ash.Changeset.get_attribute(changeset, :name),
      host_pattern: Ash.Changeset.get_attribute(changeset, :host_pattern),
      priority: Ash.Changeset.get_attribute(changeset, :priority),
      enabled: Ash.Changeset.get_attribute(changeset, :enabled),
      conditions: Ash.Changeset.get_attribute(changeset, :conditions) || [],
      parameters: parameters(changeset),
      context: declared_context(changeset)
    })
  end

  # Read once per save: the context checks keep what they read on the
  # changeset (`@others_key`) for the inner parameter checks.
  defp tenant_pipelines(%{context: %{@others_key => others}}), do: {:ok, others}

  defp tenant_pipelines(changeset) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    own_id = Ash.Changeset.get_attribute(changeset, :id)

    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select(
      [:id, :name, :host_pattern, :priority, :enabled, :conditions, :parameters, :context] ++
        Flow.keys()
    )
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        {:ok, Enum.reject(pipelines, &(own_id != nil and &1.id == own_id))}

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} to check parameters and context: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  defp add_errors(changeset, errors) do
    Logger.warning("Pipeline refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}")

    Enum.reduce(errors, changeset, fn {field, message}, acc ->
      Ash.Changeset.add_error(acc, field: field, message: message)
    end)
  end

  defp add_warnings(changeset, []), do: changeset

  defp add_warnings(changeset, warnings) do
    Enum.each(
      warnings,
      &Logger.warning("Pipeline #{Ash.Changeset.get_attribute(changeset, :name)}: #{&1}")
    )

    Ash.Changeset.put_context(
      changeset,
      ValidateSections.warnings_key(),
      Map.get(changeset.context, ValidateSections.warnings_key(), []) ++ warnings
    )
  end

  defp unread_warnings(declared, reads) do
    for name <- declared, name not in reads do
      "parameter #{name} is declared and no step reads it"
    end
  end

  # What the pipelines that call this one pass, against its call
  # parameters.
  defp caller_warnings(changeset, parameters) do
    if Map.get(changeset.context, ValidateSections.import_key()) == true do
      []
    else
      pipeline = %{
        id: Ash.Changeset.get_attribute(changeset, :id),
        name: Ash.Changeset.get_attribute(changeset, :name),
        tenant_id: Ash.Changeset.get_attribute(changeset, :tenant_id)
      }

      case Callers.call_sites(pipeline) do
        {:ok, callers} ->
          calls = Declarations.input_parameters(parameters)
          declared = Declarations.names(calls)
          required = Declarations.required(calls)

          for caller <- callers,
              %{step_id: step_id, passes: passes} when is_list(passes) <- caller.calls,
              message <- call_site_warnings(passes, declared, required) do
            "#{caller.name} (#{caller.id}) step #{step_id} #{message}"
          end

        {:error, _logged} ->
          []
      end
    end
  end

  defp call_site_warnings(passes, declared, required) do
    missing = for name <- required, name not in passes, do: name
    unknown = for name <- passes, name not in declared, do: name

    Enum.map(missing, &"does not pass #{&1}, which this pipeline requires: the call fails") ++
      Enum.map(unknown, &"passes #{&1}, which is not an input parameter of this pipeline")
  end
end
