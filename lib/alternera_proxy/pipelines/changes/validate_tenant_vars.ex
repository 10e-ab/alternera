defmodule AlterneraProxy.Pipelines.Changes.ValidateTenantVars do
  @moduledoc """
  Checks the tenant-variable references (`Pipelines.TenantVars`) of what a
  pipeline write changes: its flow and On error (as `Changes.ValidateSections`
  left them) and its match conditions.

    * **Placement.** A secret reference (`{{secret.NAME}}`) only in a
      setting whose plugin allows one (`templates/1`): never in a
      condition, a Fail message, a Respond answer or anything that goes
      to the client.
    * **Licensing.** A reference the stored pipeline did not already hold
      needs the `variables` licence feature, so a lapsed installation can
      keep, edit around and remove what it has but not add new ones.
    * **Kind.** A reference must match the variable it names: `{{NAME}}` a
      plain variable, `{{secret.NAME}}` a secret one. A name the tenant
      does not define is not refused (an import comes before its
      variables); the step fails with `unresolved_variable` until it is
      defined, and the editor warns (`TenantVars.warnings/3`). An import
      skips this check for the same reason.

  A reference the stored pipeline already held is not checked for its
  licence or its kind again, so a write that changes something else is
  never refused for what it did not touch.
  """
  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Pipelines.Changes.ValidateSections
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.TenantVars

  @impl true
  def change(changeset, _opts, _context) do
    sections =
      Enum.reduce(Flow.keys(), %{}, fn section, acc ->
        case Ash.Changeset.fetch_change(changeset, section) do
          {:ok, nodes} -> Map.put(acc, section, nodes || [])
          :error -> acc
        end
      end)

    conditions =
      case Ash.Changeset.fetch_change(changeset, :conditions) do
        {:ok, conditions} -> conditions
        :error -> nil
      end

    case TenantVars.templates_of(sections, conditions) do
      [] -> changeset
      templates -> validate(changeset, templates, sections, conditions)
    end
  end

  defp validate(changeset, templates, sections, conditions) do
    stored = stored_refs(changeset, sections, conditions)

    new_templates =
      Enum.reject(templates, fn
        {:unreadable, _id} -> true
        {text, _kind} -> only_stored?(text, stored)
      end)

    import? = Map.get(changeset.context, ValidateSections.import_key()) == true

    # Placement first: it needs no variables and no licence. A step whose
    # settings could not be read for references fails closed.
    placement =
      TenantVars.placement_errors(templates) ++
        Enum.map(
          TenantVars.unreadable(templates),
          &"the #{&1} step's settings could not be checked for variable references"
        )

    licence =
      if new_templates != [] and not TenantVars.licensed?(),
        do: ["a variable reference needs the variables licence feature"],
        else: []

    kind =
      if import? or new_templates == [] do
        []
      else
        tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
        environment = TenantVars.environment(changeset.data)
        TenantVars.kind_errors(new_templates, TenantVars.scope(tenant_id, environment))
      end

    case Enum.uniq(placement ++ licence ++ kind) do
      [] ->
        changeset

      errors ->
        Logger.warning("Pipeline variable references refused: #{Enum.join(errors, "; ")}")

        field = error_field(sections, conditions)

        Enum.reduce(errors, changeset, fn message, acc ->
          Ash.Changeset.add_error(acc, field: field, message: message)
        end)
    end
  end

  # The references the stored pipeline held in what this write changes.
  defp stored_refs(%{data: %{} = data}, sections, conditions) do
    stored_sections = Map.new(Map.keys(sections), &{&1, Map.get(data, &1) || []})
    stored_conditions = if conditions, do: Map.get(data, :conditions), else: nil

    stored_sections
    |> TenantVars.templates_of(stored_conditions)
    |> Enum.map(&elem(&1, 0))
    |> TenantVars.refs_in()
  end

  defp stored_refs(_changeset, _sections, _conditions), do: %{plain: [], secret: []}

  defp only_stored?(text, stored) do
    %{plain: plain, secret: secret} = TenantVars.refs(text)
    plain -- stored.plain == [] and secret -- stored.secret == []
  end

  defp error_field(sections, _conditions) when map_size(sections) > 0,
    do: sections |> Map.keys() |> hd()

  defp error_field(_sections, _conditions), do: :conditions
end
