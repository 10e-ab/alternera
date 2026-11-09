defmodule AlterneraProxy.Pipelines.Changes.SnapshotLinkedExchange do
  @moduledoc """
  Keeps `linked_exchange_snapshot` in step with `source_exchange_id`: a copy
  of the exchange (`Pipelines.ExchangeSnapshot.build_for_pipeline/1`) and the
  time it was taken (`linked_exchange_snapshot_at`) whenever the link is
  set or changed, both cleared when the link is cleared. A write that
  leaves the link alone leaves the copy alone.

  The copy holds what a preview reads off the recording besides the
  exchange, which retention deletes on its own schedule: the exchange's
  executions, every pipeline's (`ExchangeSnapshot.put_recording/3`), and the
  outputs of the calls the steps made, built now while those calls are
  still stored (`ApiActions.recorded_outputs_of_stored/4`).

  The exchange is the one `SeedFromExchange` or `ValidateSourceExchange`
  already read on the same action (the changeset context's
  `:linked_exchange`), or else it is read here, in the pipeline's tenant,
  as the system actor (the write policies already require `tenant_admin`
  in that tenant, who may read its exchanges). An exchange that cannot be
  read leaves the pipeline without a copy, logged; `:create` does not
  refuse an unknown id, so neither does this.

  With `refresh: true` (`:refresh_exchange_copy`) the copy is taken again
  although the link stays, and an exchange that cannot be read leaves the
  copy there is: retention may have deleted it, and then the old copy is
  all that is left (`Pipelines.ExchangeCopyRefresh`).
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Pipelines.ApiActions
  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxy.Pipelines.ExchangeSnapshot
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemActor

  @impl true
  def change(%Ash.Changeset{valid?: false} = changeset, _opts, _context), do: changeset

  def change(changeset, opts, _context) do
    exchange_id = Ash.Changeset.get_attribute(changeset, :source_exchange_id)

    cond do
      Keyword.get(opts, :refresh, false) and is_binary(exchange_id) ->
        snapshot(changeset, exchange_id, :keep)

      Ash.Changeset.changing_attribute?(changeset, :source_exchange_id) ->
        snapshot(changeset, exchange_id, :clear)

      true ->
        changeset
    end
  end

  defp snapshot(changeset, nil, _unreadable), do: put(changeset, nil, nil)

  defp snapshot(changeset, exchange_id, unreadable) do
    case exchange(changeset, exchange_id) do
      {:ok, exchange} ->
        copy =
          exchange
          |> ExchangeSnapshot.build_for_pipeline()
          |> ExchangeSnapshot.put_recording(
            executions(changeset, exchange_id),
            recorded_outputs(changeset, exchange_id)
          )

        put(changeset, copy, DateTime.utc_now())

      :error when unreadable == :keep ->
        changeset

      :error ->
        put(changeset, nil, nil)
    end
  end

  defp put(changeset, snapshot, at) do
    Ash.Changeset.force_change_attributes(changeset, %{
      linked_exchange_snapshot: snapshot,
      linked_exchange_snapshot_at: at
    })
  end

  # Failed reads are logged where they fail; the copy then has no recording.
  defp executions(changeset, exchange_id) do
    case ExchangeExecutions.load(exchange_id, SystemActor.new(), tenant_id(changeset)) do
      {:ok, %{executions: executions}} -> executions
      {:error, _logged} -> []
    end
  end

  defp recorded_outputs(%{data: %{id: id} = pipeline} = changeset, exchange_id)
       when is_binary(id) do
    ApiActions.recorded_outputs_of_stored(
      pipeline,
      exchange_id,
      SystemActor.new(),
      tenant_id(changeset)
    )
  end

  defp recorded_outputs(_new_pipeline, _exchange_id), do: %{}

  defp tenant_id(changeset),
    do: Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant

  defp exchange(changeset, exchange_id) do
    case changeset.context do
      %{linked_exchange: %{id: ^exchange_id} = exchange} -> {:ok, exchange}
      _ -> read(changeset, exchange_id)
    end
  end

  defp read(changeset, exchange_id) do
    tenant_id = tenant_id(changeset)

    case Ash.get(HttpExchange, exchange_id,
           actor: SystemActor.new(),
           tenant: tenant_id,
           error?: false
         ) do
      {:ok, %HttpExchange{} = exchange} ->
        {:ok, exchange}

      {:ok, nil} ->
        Logger.warning(
          "Pipeline #{inspect(changeset.data.id)}: linked exchange #{exchange_id} is not " <>
            "recorded in tenant #{inspect(tenant_id)}; no copy of it is kept"
        )

        :error

      {:error, error} ->
        Logger.error(
          "Pipeline #{inspect(changeset.data.id)}: failed to read linked exchange " <>
            "#{exchange_id} to copy it: #{inspect(error)}"
        )

        :error
    end
  end
end
