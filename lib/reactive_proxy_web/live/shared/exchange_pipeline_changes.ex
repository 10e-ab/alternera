defmodule ReactiveProxyWeb.Live.Shared.ExchangePipelineChanges do
  @moduledoc """
  What the pipelines changed on an exchange, for its expanded row on the
  monitor's HTTP tab and on the search page.

  The row's details render inside a LiveView stream, where a function
  component has no viewer to mask for and every re-insert would re-run
  whatever it computes. So the LiveView computes the changes once, when it
  loads the full exchange for an expanded row, and carries them on the row
  as `:pipeline_changes` (`put/3`); `HttpExchangeComponents.http_exchange_details/1`
  only draws what it finds there. A collapsed row is never passed through
  here, so it costs nothing.

  The changes are `ReactiveProxyWeb.Components.ExchangeChanges.build/3` over
  every pipeline execution recorded for the exchange, masked for the viewer
  (`MaskingAccess.scope/2`) — the same view the Pipeline Executions modal
  shows.
  """

  require Ash.Query
  require Logger

  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxy.Pipelines.PipelineExecution
  alias ReactiveProxy.Proxy.TrafficQuery
  alias ReactiveProxyWeb.Components.ExchangeChanges

  @doc """
  `exchange` (fully loaded, as an expanded row carries it) with
  `:pipeline_changes` set to its `ExchangeChanges.t()`, read as `actor` in
  `tenant_id`. An exchange no pipeline applied to, or whose executions
  cannot be read, gets `nil`: the row then shows no Changes panel.
  """
  @spec put(map(), term(), String.t() | nil) :: map()
  def put(exchange, actor, tenant_id) do
    Map.put(exchange, :pipeline_changes, changes(exchange, actor, tenant_id))
  end

  defp changes(%{pipelines_applied: true, id: exchange_id} = exchange, actor, tenant_id)
       when is_binary(tenant_id) do
    case executions(exchange_id, actor, tenant_id) do
      {:ok, [_ | _] = executions} ->
        ExchangeChanges.build(exchange, executions, MaskingAccess.scope(actor, tenant_id))

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.error(
          "Failed to read the pipeline executions of exchange #{exchange_id} " <>
            "for its expanded row: #{inspect(error)}"
        )

        nil
    end
  end

  defp changes(_exchange, _actor, _tenant_id), do: nil

  # `pipeline_executions` is partitioned and refuses a read by `exchange_id`
  # alone; an execution is written at or after its exchange, so the
  # exchange's own id is the floor.
  defp executions(exchange_id, actor, tenant_id) do
    PipelineExecution
    |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
    |> Ash.Query.filter(exchange_id == ^exchange_id)
    |> Ash.Query.select([
      :id,
      :tenant_id,
      :exchange_id,
      :original_url,
      :transformed_url,
      :summary
    ])
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end
end
