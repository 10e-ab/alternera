defmodule AlterneraProxy.Pipelines.Changes.SeedFromExchange do
  @moduledoc """
  Fills a `:create_from_exchange` changeset from a recorded exchange
  (`Pipelines.PipelineFromExchange.seed/2`, the seed the editor opens on
  from the monitor and Search): the host the client sent as the host
  pattern, a method and a path condition (the head before the pipelines,
  when one changed it), and the default Implementation for the door the exchange came in by
  (`Flow.default_implementation/1`). The action's `name`, `enabled` and `priority` arguments
  replace the seed's when given.

  Runs after `SetTenantFromRoute`, so the exchange is read in the tenant the
  pipeline is created in; an exchange of another tenant is not found. The
  read itself runs as the system actor: the action's create policy already
  requires `tenant_admin` in that tenant, who may read its exchanges.
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Pipelines.PipelineFromExchange
  alias AlterneraProxy.Proxy.HttpExchange

  @impl true
  def change(changeset, _opts, context) do
    exchange_id = Ash.Changeset.get_argument(changeset, :exchange_id)

    tenant_id =
      Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant || context.tenant

    with {:ok, exchange} <- fetch_exchange(exchange_id, tenant_id),
         {:ok, seed} <- PipelineFromExchange.seed(exchange, tenant_id) do
      changeset
      # For `SnapshotLinkedExchange`, which copies it.
      |> Ash.Changeset.set_context(%{linked_exchange: exchange})
      |> Ash.Changeset.force_change_attributes(%{
        tenant_id: tenant_id,
        source_exchange_id: exchange.id,
        name: argument_or(changeset, :name, seed.name),
        host_pattern: seed.host_pattern,
        conditions: seed.conditions,
        before: seed.before,
        implementation: seed.implementation,
        after: seed.after,
        enabled: argument_or(changeset, :enabled, seed.enabled),
        priority: argument_or(changeset, :priority, seed.priority)
      })
    else
      {:error, message} ->
        Logger.warning(
          "Pipeline from exchange #{inspect(exchange_id)} refused (tenant #{inspect(tenant_id)}): #{message}"
        )

        Ash.Changeset.add_error(changeset, field: :exchange_id, message: message)
    end
  end

  defp fetch_exchange(nil, _tenant_id), do: {:error, "exchange_id is required"}
  defp fetch_exchange(_exchange_id, nil), do: {:error, "No tenant to read the exchange in"}

  defp fetch_exchange(exchange_id, tenant_id) do
    case Ash.get(HttpExchange, exchange_id,
           actor: AlterneraProxy.SystemActor.new(),
           tenant: tenant_id,
           error?: false
         ) do
      {:ok, %HttpExchange{} = exchange} ->
        {:ok, exchange}

      {:ok, nil} ->
        {:error, "Exchange not found"}

      {:error, error} ->
        Logger.error("Failed to read exchange #{exchange_id} for a pipeline: #{inspect(error)}")
        {:error, "Exchange not found"}
    end
  end

  defp argument_or(changeset, name, default) do
    case Ash.Changeset.get_argument(changeset, name) do
      nil -> default
      value -> value
    end
  end
end
