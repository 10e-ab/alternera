defmodule Alternera.Pipelines.Validations.MigrationPipeline do
  @moduledoc """
  Which pipeline a migration unit (`Pipelines.MigrationUnit`) may take and let
  go:

    * one is taken only when it is the tenant's and no other pipeline calls it:
      it is held from then on, and the caller's Call step would find nothing;
    * one is let go only when no environment holds it, or it is switched off:
      enabled, it would answer clients there from the next request;
    * one that answers somewhere is not exchanged for another.
  """
  use Ash.Resource.Validation

  require Logger

  alias Alternera.Pipelines.Callers
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Pipeline
  alias Ash.Changeset
  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(%{action_type: :destroy, data: unit}, _opts, _context),
    do: let_go(unit.pipeline_id, unit.tenant_id)

  def validate(changeset, _opts, _context) do
    new = Changeset.get_attribute(changeset, :pipeline_id)
    old = if changeset.action_type == :update, do: changeset.data.pipeline_id
    tenant_id = changeset.tenant || Changeset.get_attribute(changeset, :tenant_id)

    if new == old do
      :ok
    else
      with :ok <- let_go(old, tenant_id),
           :ok <- answers_nowhere(old, tenant_id),
           do: take(new, tenant_id)
    end
  end

  defp let_go(nil, _tenant_id), do: :ok

  defp let_go(id, tenant_id) do
    with {:ok, %{enabled: true, name: name}} <- read(Pipeline, id, tenant_id),
         {:ok, answers} <- answers(id, tenant_id),
         true <- Map.get(answers, nil, :old) == :old or :old in Map.values(answers) do
      refuse(
        :pipeline_id,
        "switch the pipeline #{name} off first: without the migration it would answer clients at once"
      )
    else
      {:ok, _off_or_gone} -> :ok
      false -> :ok
      _unread -> unread()
    end
  end

  defp answers_nowhere(nil, _tenant_id), do: :ok

  defp answers_nowhere(id, tenant_id) do
    with {:ok, answers} <- answers(id, tenant_id),
         false <- :new in Map.values(answers) do
      :ok
    else
      true ->
        refuse(
          :pipeline_id,
          "the pipeline answers clients: switch back to the old platform first"
        )

      :error ->
        unread()
    end
  end

  defp answers(id, tenant_id) do
    with {:ok, holds} <- MigrationUnit.holds(to_string(tenant_id)),
         do: {:ok, Map.get(holds, to_string(id), %{})}
  end

  defp take(nil, _tenant_id), do: :ok

  defp take(id, tenant_id) do
    with {:ok, %{} = pipeline} <- read(Pipeline, id, tenant_id),
         {:ok, []} <- Callers.callers_of(pipeline) do
      :ok
    else
      {:ok, nil} ->
        refuse(:pipeline_id, "the pipeline does not exist")

      {:ok, callers} ->
        names = Enum.map_join(callers, ", ", & &1.name)
        refuse(:pipeline_id, "the pipeline is called by #{names}, which would no longer find it")

      _unread ->
        unread()
    end
  end

  defp read(resource, id, tenant_id) do
    case Ash.get(resource, id, tenant: tenant_id, authorize?: false, error?: false) do
      {:ok, record} ->
        {:ok, record}

      {:error, error} ->
        Logger.error("#{inspect(resource)} #{id} of a migration was not read: #{inspect(error)}")
        :unread
    end
  end

  defp unread, do: refuse(:pipeline_id, "the pipeline could not be read")

  defp refuse(field, message),
    do: {:error, InvalidAttribute.exception(field: field, message: message)}
end
