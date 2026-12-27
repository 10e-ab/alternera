defmodule Alternera.Pipelines.Validations.MigrationBelongsTo do
  @moduledoc """
  A migration belongs to a request or to a spec of its own tenant, not to
  both: a request names its spec itself.
  """
  use Ash.Resource.Validation

  require Logger

  alias Ash.Changeset
  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Resource.Info

  @impl true
  def validate(changeset, _opts, _context) do
    if Changeset.get_attribute(changeset, :request_id) &&
         Changeset.get_attribute(changeset, :spec_id) do
      refuse(:spec_id, "a migration belongs to a request or to a spec, not to both")
    else
      with :ok <- in_tenant(changeset, :request_id, :request),
           do: in_tenant(changeset, :spec_id, :spec)
    end
  end

  defp in_tenant(changeset, field, name) do
    id = Changeset.get_attribute(changeset, field)

    if id && Changeset.changing_attribute?(changeset, field) do
      changeset.resource
      |> Info.related(name)
      |> Ash.get(id, tenant: changeset.tenant, authorize?: false, error?: false)
      |> case do
        {:ok, %{}} ->
          :ok

        {:ok, nil} ->
          refuse(field, "the #{name} does not exist")

        {:error, error} ->
          Logger.error("The #{name} #{id} of a migration was not read: #{inspect(error)}")
          refuse(field, "the #{name} could not be read")
      end
    else
      :ok
    end
  end

  defp refuse(field, message),
    do: {:error, InvalidAttribute.exception(field: field, message: message)}
end
