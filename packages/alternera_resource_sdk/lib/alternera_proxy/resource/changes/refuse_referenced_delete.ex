defmodule AlterneraProxy.Resource.Changes.RefuseReferencedDelete do
  @moduledoc """
  On every destroy of a resource-package resource: when the database refuses
  the delete because other records reference the record (AshPostgres reports
  "would leave records behind"), the error becomes
  `AlterneraProxy.Resource.Errors.Referenced`, which the REST API answers with
  409 and the other surfaces can tell from a validation error.
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Resource.Errors.Referenced

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:error, error} ->
        if left_behind?(error) do
          Logger.warning(
            "#{inspect(changeset.resource)}: delete refused, the record is still referenced"
          )

          {:error, Ash.Error.to_error_class(Referenced.exception(resource: changeset.resource))}
        else
          {:error, error}
        end

      _changeset, result ->
        result
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp left_behind?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &left_behind?/1)

  defp left_behind?(%Ash.Error.Changes.InvalidAttribute{message: "would leave records behind"}),
    do: true

  defp left_behind?(_error), do: false
end
