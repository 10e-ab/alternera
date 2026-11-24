defmodule AlterneraProxy.Resource.Changes.CheckTenantReferences do
  @moduledoc """
  On every create and update: a `belongs_to` that names a record of another
  tenant is refused with an error on that field.

  The tenant-matched foreign key (`Transformers.AddTenantReferences`)
  refuses the write in the database. AshPostgres reports that on the
  referencing field for a create, but on an update of a resource that
  references itself the constraint is the same on both ends, and the error
  reads "would leave records behind" on the primary key. This change turns
  that error, after the transaction, into one on the reference fields the
  write set, saying they name no record of this tenant. It runs after the
  transaction rather than before the write so that updates stay atomic.
  """

  use Ash.Resource.Change

  require Logger

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Resource.Info, as: ResourceInfo

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:error, error} -> {:error, on_reference_fields(changeset, error)}
      _changeset, result -> result
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp on_reference_fields(changeset, error) do
    fields = changed_references(changeset)

    if fields != [] and left_behind?(error) do
      Logger.warning(
        "#{inspect(changeset.resource)}: refused #{inspect(fields)}, no such record in tenant " <>
          "#{changeset.tenant}"
      )

      fields
      |> Enum.map(
        &InvalidAttribute.exception(
          field: &1,
          message: "names no record of this tenant",
          value: reference_value(changeset, &1)
        )
      )
      |> Ash.Error.to_error_class()
    else
      error
    end
  end

  # An atomic update holds its new values in `atomics`, not in the
  # changeset's attributes.
  defp changed_references(changeset) do
    for rel <- ResourceInfo.relationships(changeset.resource),
        rel.type == :belongs_to,
        changing?(changeset, rel.source_attribute),
        do: rel.source_attribute
  end

  defp changing?(changeset, attribute) do
    Keyword.has_key?(changeset.atomics || [], attribute) or
      (Ash.Changeset.changing_attribute?(changeset, attribute) and
         not is_nil(Ash.Changeset.get_attribute(changeset, attribute)))
  end

  defp reference_value(changeset, attribute) do
    case Keyword.fetch(changeset.atomics || [], attribute) do
      {:ok, %Ash.Query.Function.Type{arguments: [value | _]}} -> value
      {:ok, value} -> value
      :error -> Ash.Changeset.get_attribute(changeset, attribute)
    end
  end

  defp left_behind?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &left_behind?/1)

  defp left_behind?(%InvalidAttribute{message: "would leave records behind"}), do: true
  defp left_behind?(_error), do: false
end
