defmodule ReactiveProxy.Pipelines.Changes.ValidateDeclarations do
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
      call parameter or passes a name not declared (`Pipelines.Callers`).
      A callee's save is never refused for its callers; the caller's own
      save checks its calls (`ValidateSections`).

  Wrapper parameters (kind `wrapper`, spec 059 part 2 and Q10), which the
  pipelines inside a wrapper fill with a To row to `{"in": "wrapper"}`,
  are checked on a write that changes the parameters, a section or the
  match, and on every save of a pipeline that declares any (its endpoints
  change without it):

    * only on a pipeline whose Implementation is a Continue;
    * read only after the Continue (After, On error, a catch around the
      Continue);
    * an After step that writes a wrapper parameter not on or after one
      that works on the response body (the response head has reached the
      wrappers);
    * against the tenant's other pipelines (`Pipelines.Nesting`): a
      written name some wrapper that matches or may match this one
      declares, else refused; warnings for a wrapper that matches this
      endpoint and has a required wrapper parameter it does not fill, for
      two wrappers declaring one name as different types, and, on a
      wrapper, for each endpoint that matches it and does not fill a
      required one.

  The checks against the tenant read its other pipelines once per save
  (as the Call checks do), so a save of a wrapper costs one read of the
  tenant's pipelines however many endpoints it has.

  An import is not checked against callers or the tenant's other
  pipelines: they land after it.

  On a write that goes through, the warnings are put on the record's
  metadata (`:warnings`), so a tool that creates or updates a pipeline can
  return them (spec 059 FR-044).
  """
  use Ash.Resource.Change

  require Logger
  require Ash.Query

  alias ReactiveProxy.Pipelines.Callers
  alias ReactiveProxy.Pipelines.CallInputs
  alias ReactiveProxy.Pipelines.Changes.ValidateSections
  alias ReactiveProxy.Pipelines.Declarations
  alias ReactiveProxy.Pipelines.Flow
  alias ReactiveProxy.Pipelines.Nesting
  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.WrapperUpgrade

  # What changes which pipelines nest with this one (`Pipelines.Nesting`).
  @match_attributes [:conditions, :host_pattern, :priority, :enabled]

  @impl true
  def change(changeset, _opts, _context) do
    changeset =
      cond do
        Ash.Changeset.changing_attribute?(changeset, :parameters) or
            sections_changing?(changeset) ->
          changeset |> validate() |> validate_wrapper()

        # A wrapper's endpoints change without it: its save always checks
        # them. A change of the match only matters to a pipeline that
        # declares or fills wrapper parameters (an enable toggle of any
        # other reads nothing).
        wrapper_parameters(changeset) != [] or
            (Enum.any?(@match_attributes, &Ash.Changeset.changing_attribute?(changeset, &1)) and
               Nesting.fills(lists(changeset)) != []) ->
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

  defp wrapper_parameters(changeset) do
    parameters = parameters(changeset)

    if is_list(parameters) and Declarations.errors(parameters) == [],
      do: Declarations.wrapper_parameters(parameters),
      else: []
  end

  defp validate(changeset) do
    parameters = parameters(changeset)

    case Declarations.errors(parameters) do
      [] ->
        parameters = Declarations.normalize(parameters)

        changeset
        |> Ash.Changeset.force_change_attribute(:parameters, parameters)
        |> check_legacy_lua()
        |> check_reads(parameters)

      errors ->
        Logger.warning("Pipeline parameters refused: #{Enum.join(errors, "; ")}")

        Enum.reduce(errors, changeset, fn message, acc ->
          Ash.Changeset.add_error(acc, field: :parameters, message: message)
        end)
    end
  end

  # Lua's `provided` global went with spec 059 Q10: a script still
  # indexing it would fail on every run with "attempt to index a nil
  # value", so the save refuses it and names the replacement.
  defp check_legacy_lua(changeset) do
    errors =
      for {section, nodes} <- lists(changeset),
          {id, true} <-
            Node.walk(nodes, section, fn node, path ->
              {Node.id(node) || path, legacy_lua?(node)}
            end) do
        {section,
         "#{section} step #{id}: Lua reads provided, which is now input: a wrapper declares " <>
           "the value as a parameter of kind wrapper and reads it as input.<name>"}
      end

    case errors do
      [] -> changeset
      errors -> add_errors(changeset, errors)
    end
  end

  defp legacy_lua?(%{"plugin" => "script", "settings" => %{"source" => source}}),
    do: WrapperUpgrade.indexes_lua_global?(source, "provided")

  defp legacy_lua?(_node), do: false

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

  # -- wrapper parameters (spec 059 part 2, Q10) -----------------------------

  defp validate_wrapper(%{valid?: false} = changeset), do: changeset

  defp validate_wrapper(changeset) do
    wrapper = wrapper_parameters(changeset)
    lists = lists(changeset)
    continue? = Flow.pivot_kind(lists) == :continue

    errors =
      continue_errors(wrapper, continue?) ++
        read_errors(lists, wrapper, continue?) ++ timing_errors(lists)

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
       "wrapper parameter(s) #{Enum.join(Declarations.names(wrapper), ", ")}: only a pipeline " <>
         "whose Implementation is a Continue has wrapper parameters, which the pipelines " <>
         "inside it fill"}
    ]

  # A wrapper reads a wrapper parameter after its Continue only (After, On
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
       "#{section} step #{id}: reads wrapper parameter #{Enum.join(early, ", ")} before the " <>
         "pipelines inside have run: it is read once they have answered, in After, On " <>
         "error, or a catch around the Continue"}
    end
  end

  # A wrapper parameter must be written before the response head reaches
  # the wrappers: not by an After step that works on the response body,
  # nor by one after such a step.
  defp timing_errors(lists) do
    after_nodes = Map.get(lists, :after, [])
    writers = Nesting.wrapper_writes(after_nodes, :after)

    if writers == [] do
      []
    else
      body_ids = response_body_steps(after_nodes)
      order = after_nodes |> Node.steps_in() |> Enum.map(& &1["id"])
      first = Enum.find_index(order, &(&1 in body_ids))

      for {id, names} <- writers,
          first != nil,
          (Enum.find_index(order, &(&1 == id)) || -1) >= first do
        {:after,
         "after step #{id}: writes wrapper parameter #{Enum.join(names, ", ")} after the " <>
           "response head has reached the wrappers (this or an earlier After step works on the " <>
           "response body); write it before the body is read"}
      end
    end
  end

  # The ids of the After steps that run in the response body phase, as
  # prepared (`Runner.prepare/2`: a step's `needs`).
  defp response_body_steps(nodes) do
    %{after: nodes}
    |> Runner.prepare(%{})
    |> collect_body_steps()
  end

  defp collect_body_steps(%{needs: needs, id: id} = step) when is_list(needs) do
    own = if :response_body in needs, do: [id], else: []
    own ++ collect_body_steps(Map.drop(step, [:needs, :id]))
  end

  defp collect_body_steps(%{} = map) when not is_struct(map),
    do: map |> Map.values() |> Enum.flat_map(&collect_body_steps/1)

  defp collect_body_steps(list) when is_list(list), do: Enum.flat_map(list, &collect_body_steps/1)
  defp collect_body_steps(_other), do: []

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
              {id, names} <- Nesting.wrapper_writes(nodes, section),
              name <- names,
              name not in declared do
            {section,
             "#{section} step #{id}: no pipeline that may wrap this one has a wrapper " <>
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
  # required wrapper parameter it does not fill.
  defp endpoint_warnings(me, wrappers) do
    if Nesting.endpoint?(me) do
      fills = Nesting.fills(me)

      for %{class: :matches, pipeline: wrapper, parameters: parameters} <- wrappers,
          name <- Declarations.required(parameters),
          name not in fills do
        "#{wrapper.name} (#{wrapper.id}) has a required wrapper parameter #{name}, and this " <>
          "pipeline does not fill it: it reads as missing there"
      end
    else
      []
    end
  end

  # Two wrappers around this one declare a name it fills as different types.
  defp type_warnings(me, wrappers) do
    for name <- Nesting.fills(me),
        typed =
          for(
            %{pipeline: wrapper, parameters: parameters} <- wrappers,
            entry <- parameters,
            entry["name"] == name,
            do: {entry["type"] || "text", wrapper.name}
          ),
        typed |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() > 1 do
      "wrapper parameter #{name} is declared " <>
        Enum.map_join(typed, " and ", fn {type, wrapper} -> "as #{type} by #{wrapper}" end)
    end
  end

  # Endpoints that match this wrapper and do not fill a required wrapper
  # parameter.
  defp wrapper_warnings(me, wrapper, others) do
    required = Declarations.required(wrapper)

    for %{class: :matches, pipeline: endpoint, fills: fills} <- Nesting.inner(me, others),
        name <- required,
        name not in fills do
      "#{endpoint.name} (#{endpoint.id}) matches this pipeline and does not fill wrapper " <>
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
      parameters: parameters(changeset)
    })
  end

  defp tenant_pipelines(changeset) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    own_id = Ash.Changeset.get_attribute(changeset, :id)

    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select(
      [:id, :name, :host_pattern, :priority, :enabled, :conditions, :parameters] ++ Flow.keys()
    )
    |> Ash.read(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        {:ok, Enum.reject(pipelines, &(own_id != nil and &1.id == own_id))}

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} to check wrapper parameters: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  defp add_errors(changeset, errors) do
    Logger.warning(
      "Pipeline wrapper parameters refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}"
    )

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
          calls = Declarations.call_parameters(parameters)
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
      Enum.map(unknown, &"passes #{&1}, which is not a call parameter of this pipeline")
  end
end
