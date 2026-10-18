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

  An import is not checked against callers: they land after it.

  On a write that goes through, the warnings are put on the record's
  metadata (`:warnings`), so a tool that creates or updates a pipeline can
  return them (spec 059 FR-044).
  """
  use Ash.Resource.Change

  require Logger

  alias ReactiveProxy.Pipelines.Callers
  alias ReactiveProxy.Pipelines.CallInputs
  alias ReactiveProxy.Pipelines.Changes.ValidateSections
  alias ReactiveProxy.Pipelines.Declarations
  alias ReactiveProxy.Pipelines.Flow

  @impl true
  def change(changeset, _opts, _context) do
    changeset =
      if Ash.Changeset.changing_attribute?(changeset, :parameters) or
           sections_changing?(changeset),
         do: validate(changeset),
         else: changeset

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
