defmodule AlterneraProxy.Pipelines.Changes.SnapshotLinkedExchange do
  @moduledoc """
  Keeps `linked_exchange_snapshot` in step with `source_exchange_id`: a copy
  of the exchange (`Testing.ExchangeSnapshot.build_for_pipeline/1`) and the
  time it was taken (`linked_exchange_snapshot_at`) whenever the link is
  set or changed, both cleared when the link is cleared. A write that
  leaves the link alone leaves the copy alone.

  The exchange is the one `SeedFromExchange` or `ValidateSourceExchange`
  already read on the same action (the changeset context's
  `:linked_exchange`), or else it is read here, in the pipeline's tenant,
  as the system actor (the write policies already require `tenant_admin`
  in that tenant, who may read its exchanges). An exchange that cannot be
  read leaves the pipeline without a copy, logged; `:create` does not
  refuse an unknown id, so neither does this.
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Testing.ExchangeSnapshot

  @impl true
  def change(%Ash.Changeset{valid?: false} = changeset, _opts, _context), do: changeset

  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :source_exchange_id) do
      snapshot(changeset, Ash.Changeset.get_attribute(changeset, :source_exchange_id))
    else
      changeset
    end
  end

  defp snapshot(changeset, nil), do: put(changeset, nil, nil)

  defp snapshot(changeset, exchange_id) do
    case exchange(changeset, exchange_id) do
      {:ok, exchange} ->
        put(changeset, ExchangeSnapshot.build_for_pipeline(exchange), DateTime.utc_now())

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

  defp exchange(changeset, exchange_id) do
    case changeset.context do
      %{linked_exchange: %{id: ^exchange_id} = exchange} -> {:ok, exchange}
      _ -> read(changeset, exchange_id)
    end
  end

  defp read(changeset, exchange_id) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant

    case Ash.get(HttpExchange, exchange_id,
           actor: AlterneraProxy.SystemActor.new(),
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
