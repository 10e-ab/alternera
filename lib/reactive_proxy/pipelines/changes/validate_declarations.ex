defmodule ReactiveProxy.Pipelines.Changes.ValidateDeclarations do
  @moduledoc """
  Checks a pipeline's declared parameters (`Pipelines.Declarations`, spec
  059 FR-001, FR-004, FR-005) on every write that changes them or a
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
      parameter or passes a name not declared (`Pipelines.Callers`). A
      callee's save is never refused for its callers; the caller's own
      save checks its calls (`ValidateSections`).

  A wrapper's expected values (`expects`, spec 059 part 2) are checked
  on a write that changes them, a section or the match, and on every save
  of a pipeline that expects any (its endpoints change without it):

    * the declaration (`Declarations.expects_errors/1`), only on a
      pipeline whose Implementation is a Continue;
    * a node that reads `provided` (`Nesting.provided_reads/2`) only in a
      wrapper, after its Continue (After, On error, a catch around the
      Continue), and only the names it expects;
    * an After step that writes `provided` not on or after one that works
      on the response body (the response head has reached the wrappers);
    * against the tenant's other pipelines (`Pipelines.Nesting`): a
      written name some wrapper that matches or may match this one
      expects, else refused; warnings for a wrapper that matches this
      endpoint and expects a required value it does not provide, for two
      wrappers expecting one name as different types, and, on a wrapper,
      for each endpoint that matches it and does not provide a required
      value.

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

  # What changes which pipelines nest with this one (`Pipelines.Nesting`).
  @match_attributes [:conditions, :host_pattern, :priority, :enabled]

  @impl true
  def change(changeset, _opts, _context) do
    changeset =
      cond do
        Ash.Changeset.changing_attribute?(changeset, :parameters) or
            sections_changing?(changeset) ->
          changeset |> validate() |> validate_expects()

        # A wrapper's endpoints change without it: its save always checks
        # them. A change of the match only matters to a pipeline that
        # expects or provides values (an enable toggle of any other reads
        # nothing).
        Ash.Changeset.changing_attribute?(changeset, :expects) or
          expects(changeset) != [] or
            (Enum.any?(@match_attributes, &Ash.Changeset.changing_attribute?(changeset, &1)) and
               Nesting.provides(lists(changeset)) != []) ->
          validate_expects(changeset)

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

  defp validate(changeset) do
    parameters = Ash.Changeset.get_attribute(changeset, :parameters) || []

    case Declarations.errors(parameters) do
      [] ->
        parameters = Declarations.normalize(parameters)

        changeset
        |> Ash.Changeset.force_change_attribute(:parameters, parameters)
        |> check_reads(parameters)

      errors ->
        Logger.warning("Pipeline parameters refused: #{Enum.join(errors, "; ")}")

        Enum.reduce(errors, changeset, fn message, acc ->
          Ash.Changeset.add_error(acc, field: :parameters, message: message)
        end)
    end
  end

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

  # -- expected values and provided values (spec 059 part 2) --------------

  # The expected values as they will stand; `[]` when the record was read
  # without them (a bulk action's select): nothing to check then.
  defp expects(changeset) do
    case Ash.Changeset.get_attribute(changeset, :expects) do
      %Ash.NotLoaded{} -> []
      nil -> []
      expects -> expects
    end
  end

  defp validate_expects(%{valid?: false} = changeset), do: changeset

  defp validate_expects(changeset) do
    expects = expects(changeset)

    case Declarations.expects_errors(expects) do
      [] ->
        expects = Declarations.normalize(expects)

        changeset
        |> Ash.Changeset.force_change_attribute(:expects, expects)
        |> check_provided(expects)

      errors ->
        Logger.warning("Pipeline expected values refused: #{Enum.join(errors, "; ")}")

        Enum.reduce(errors, changeset, fn message, acc ->
          Ash.Changeset.add_error(acc, field: :expects, message: message)
        end)
    end
  end

  defp check_provided(changeset, expects) do
    lists = lists(changeset)
    continue? = Flow.pivot_kind(lists) == :continue

    errors =
      continue_errors(expects, continue?) ++
        read_errors(lists, expects, continue?) ++ timing_errors(lists)

    cond do
      errors != [] ->
        add_errors(changeset, errors)

      Map.get(changeset.context, ValidateSections.import_key()) == true ->
        changeset

      true ->
        check_nesting(changeset, lists, expects, continue?)
    end
  end

  defp continue_errors([], _continue?), do: []
  defp continue_errors(_expects, true), do: []

  defp continue_errors(_expects, false),
    do: [
      {:expects,
       "only a pipeline whose Implementation is a Continue expects values from the " <>
         "pipelines inside it"}
    ]

  # A wrapper reads `provided` after its Continue only (After, On error, a
  # catch around the Continue), and only the names it expects.
  defp read_errors(lists, expects, continue?) do
    expected = Declarations.names(expects)

    for {section, nodes} <- lists,
        {id, path, names} <- Nesting.provided_reads(nodes, section),
        message <- read_problems(section, path, names, expected, continue?) do
      {section, "#{section} step #{id}: #{message}"}
    end
  end

  defp read_problems(_section, _path, names, _expected, false),
    do: [
      "reads provided #{Enum.join(names, ", ")}, and this pipeline has no Continue: only a " <>
        "wrapper reads what the pipelines inside it provided"
    ]

  defp read_problems(section, path, names, expected, true) do
    if section in [:after, :on_error] or
         (section == :implementation and String.contains?(path, "/catch:")) do
      for name <- names, name not in expected do
        "expects no value #{name} " <>
          if(expected == [],
            do: "(it expects none)",
            else: "(expects: #{Enum.join(expected, ", ")})"
          )
      end
    else
      [
        "reads provided #{Enum.join(names, ", ")} before the pipelines inside have run: it is " <>
          "read after the Continue (After, On error, a catch around the Continue)"
      ]
    end
  end

  # A provided value must be written before the response head reaches the
  # wrappers: not by an After step that works on the response body, nor by
  # one after such a step.
  defp timing_errors(lists) do
    after_nodes = Map.get(lists, :after, [])
    writers = Nesting.provided_writes(after_nodes, :after)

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
         "after step #{id}: writes provided #{Enum.join(names, ", ")} after the response " <>
           "head has reached the wrappers (this or an earlier After step works on the " <>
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
  # around this one expects (else refused), and the warnings.
  defp check_nesting(changeset, lists, expects, continue?) do
    case tenant_pipelines(changeset) do
      {:ok, others} ->
        me = as_pipeline(changeset, lists, expects)
        wrappers = Nesting.wrappers(me, others)
        expected = wrappers |> Enum.flat_map(&Declarations.names(&1.expects)) |> Enum.uniq()

        errors =
          for {section, nodes} <- lists,
              {id, names} <- Nesting.provided_writes(nodes, section),
              name <- names,
              name not in expected do
            {section,
             "#{section} step #{id}: no pipeline that may wrap this one expects #{name}, so " <>
               "nothing reads it"}
          end

        if errors == [] do
          warnings =
            endpoint_warnings(me, wrappers) ++
              type_warnings(me, wrappers) ++
              if(continue? and expects != [], do: wrapper_warnings(me, expects, others), else: [])

          add_warnings(changeset, warnings)
        else
          add_errors(changeset, errors)
        end

      {:error, _logged} ->
        changeset
    end
  end

  # This one is an endpoint inside a wrapper that matches it and expects a
  # required value it does not provide.
  defp endpoint_warnings(me, wrappers) do
    if Nesting.endpoint?(me) do
      provides = Nesting.provides(me)

      for %{class: :matches, pipeline: wrapper, expects: expects} <- wrappers,
          name <- Declarations.required(expects),
          name not in provides do
        "#{wrapper.name} (#{wrapper.id}) expects #{name} from the pipelines inside it, and " <>
          "this one does not provide it: the value reads as missing there"
      end
    else
      []
    end
  end

  # Two wrappers around this one expect a name it provides as different types.
  defp type_warnings(me, wrappers) do
    for name <- Nesting.provides(me),
        typed =
          for(
            %{pipeline: wrapper, expects: expects} <- wrappers,
            entry <- expects,
            entry["name"] == name,
            do: {entry["type"] || "text", wrapper.name}
          ),
        typed |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() > 1 do
      "#{name} is expected " <>
        Enum.map_join(typed, " and ", fn {type, wrapper} -> "as #{type} by #{wrapper}" end)
    end
  end

  # Endpoints that match this wrapper and do not provide a required value.
  defp wrapper_warnings(me, expects, others) do
    required = Declarations.required(expects)

    for %{class: :matches, pipeline: endpoint, provides: provides} <- Nesting.inner(me, others),
        name <- required,
        name not in provides do
      "#{endpoint.name} (#{endpoint.id}) matches this pipeline and does not provide #{name}: " <>
        "the value reads as missing when it answers"
    end
  end

  defp as_pipeline(changeset, lists, expects) do
    lists
    |> Map.merge(%{
      id: Ash.Changeset.get_attribute(changeset, :id),
      name: Ash.Changeset.get_attribute(changeset, :name),
      host_pattern: Ash.Changeset.get_attribute(changeset, :host_pattern),
      priority: Ash.Changeset.get_attribute(changeset, :priority),
      enabled: Ash.Changeset.get_attribute(changeset, :enabled),
      conditions: Ash.Changeset.get_attribute(changeset, :conditions) || [],
      expects: expects
    })
  end

  defp tenant_pipelines(changeset) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    own_id = Ash.Changeset.get_attribute(changeset, :id)

    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select(
      [:id, :name, :host_pattern, :priority, :enabled, :conditions, :expects] ++ Flow.keys()
    )
    |> Ash.read(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        {:ok, Enum.reject(pipelines, &(own_id != nil and &1.id == own_id))}

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} to check provided values: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  defp add_errors(changeset, errors) do
    Logger.warning(
      "Pipeline provided values refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}"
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

  # What the pipelines that call this one pass, against the declaration.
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
          declared = Declarations.names(parameters)
          required = Declarations.required(parameters)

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
      Enum.map(unknown, &"passes #{&1}, which is not a parameter of this pipeline")
  end
end
