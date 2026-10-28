defmodule AlterneraProxy.Pipelines.Changes.RefuseDeleteWhileCalled do
  @moduledoc """
  Refuses to delete a pipeline that another pipeline of the tenant calls,
  naming the callers: the calls would otherwise fail with `not_found` on
  every exchange. What counts as a call is `Pipelines.Callers.callers_of/1`
  (a Call step by id or name, a literal `pipeline.call` in a Script, in any
  section at any depth). Disabling the pipeline is allowed; deleting it
  after its callers no longer call it too.

  When the tenant's pipelines cannot be read the callers are unknown, and
  the delete is refused rather than let through.
  """
  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Pipelines.Callers

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      pipeline = changeset.data

      # A bulk destroy can hand over a record without its tenant_id; the
      # changeset always has the tenant.
      tenant_id = changeset.tenant || Map.get(pipeline, :tenant_id)

      case callers(%{pipeline | tenant_id: tenant_id}) do
        {:ok, []} ->
          changeset

        {:ok, names} ->
          Logger.warning(
            "Refused to delete pipeline #{inspect(pipeline.name)} (#{pipeline.id}): " <>
              "called by #{Enum.join(names, ", ")}"
          )

          Ash.Changeset.add_error(changeset,
            field: :id,
            message:
              "#{pipeline.name} is called by #{Enum.join(names, ", ")}: remove those calls first, or disable it"
          )

        {:error, _error} ->
          Logger.error(
            "Refused to delete pipeline #{pipeline.id}: its callers could not be checked"
          )

          Ash.Changeset.add_error(changeset,
            field: :id,
            message:
              "#{pipeline.name} was not deleted: the pipelines that may call it could not be checked"
          )
      end
    end)
  end

  defp callers(pipeline) do
    with {:ok, callers} <- Callers.callers_of(pipeline), do: {:ok, Enum.map(callers, & &1.name)}
  end
end
