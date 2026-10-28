defmodule AlterneraProxyWeb.Live.Shared.ExchangePipelineChanges do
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

  The changes are `AlterneraProxyWeb.Components.ExchangeChanges.build/3` over
  what the exchange records and every pipeline execution recorded for it
  (none is needed, see `put/3`), masked by the tenant's
  lists for every viewer — the same view the Pipeline Executions modal
  shows. A viewer `AlterneraProxy.MaskingAccess.unmasked?/2` allows still gets the masked
  form: the row is cached (`expanded_exchange_cache`, the search result
  caches) and outlives the permission, and the panes beside the panel show
  the masked form too, with a peek for the single value
  (`AlterneraProxyWeb.Live.Shared.MaskingReveal`). The panel has no peek.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxyWeb.Components.ExchangeChanges

  # How long after an exchange is stored its pipeline executions may still be
  # on their way. They are written by a task started after the exchange is
  # broadcast (`ExchangeBuffer`, `HttpExchangeRecorder`), retried with backoff
  # on a failed insert; an exchange older than this that has none never gets
  # any (its compiled version does not record executions).
  @executions_grace_ms 120_000

  @doc """
  `exchange` (fully loaded, as an expanded row carries it) with
  `:pipeline_changes` set to its `ExchangeChanges.t()`, read as `actor` in
  `tenant_id`. An exchange no pipeline applied to gets `nil`: the row then
  shows no Changes panel.

  An exchange a pipeline applied to always gets a panel. What the exchange
  records itself (`original_request`, `original_response`,
  `rewritten_bodies`) is enough for the request head, the response headers
  and the bodies; the executions, when there are any, add the steps'
  outcomes and what an exchange recorded before those columns lacks. With
  none (not written yet, or a compiled version that does not record them)
  the panel covers `length(applied_pipeline_ids)` pipelines.

  A panel built while the executions may still arrive is marked
  `provisional?: true` (`provisional?/1`): the caller must not cache it, so
  the next render builds it again.

  The same read gives `:pipeline_stop`, how the pipelines ended the
  exchange as their executions recorded it (`stop/1`), for the Pipelines
  group's outcome line; `nil` with no executions.
  """
  @spec put(map(), term(), String.t() | nil) :: map()
  def put(exchange, actor, tenant_id) do
    {changes, executions} = changes(exchange, actor, tenant_id)

    exchange
    |> Map.put(:pipeline_changes, changes)
    |> Map.put(:pipeline_stop, stop(executions))
  end

  @doc """
  How the pipelines ended an exchange, from its executions' summaries
  (`Pipelines.StepOutcomes.record_stop/2`): `answered_by` (`%{pipeline_id,
  step_id}` of the step that answered, `%{test_id}` for a mock that
  answered in its place), `replaced_answer_of` (`%{pipeline_id, step_id}`
  of the answer that mock replaced), `handled_by` (the pipeline whose On
  error ran) and `error` (the error, with its type, message and step), each
  the first execution that has one, or nil. Nil when there are no
  executions or none recorded a stop.
  """
  @spec stop([map()]) :: map() | nil
  def stop(executions) do
    summaries = Enum.map(executions, &(Map.get(&1, :summary) || %{}))

    stop = %{
      answered_by: first_value(summaries, "answered_by"),
      handled_by: first_value(summaries, "handled_by"),
      error: first_value(summaries, "error"),
      replaced_answer_of: first_value(summaries, "replaced_answer_of")
    }

    if Enum.all?(Map.values(stop), &is_nil/1), do: nil, else: stop
  end

  # Summaries come back from jsonb with string keys; a freshly built one
  # (a test, the recorder's own map) has atoms.
  defp first_value(summaries, key) do
    Enum.find_value(summaries, fn summary ->
      Map.get(summary, key) || Map.get(summary, String.to_existing_atom(key))
    end)
  end

  @doc """
  Whether `exchange`'s Changes panel (`put/3`) was built without pipeline
  executions that may still be written: a row carrying one is not cached.
  """
  @spec provisional?(map()) :: boolean()
  def provisional?(%{pipeline_changes: %{provisional?: true}}), do: true
  def provisional?(_exchange), do: false

  defp changes(%{pipelines_applied: true, id: exchange_id} = exchange, actor, tenant_id)
       when is_binary(tenant_id) do
    case executions(exchange_id, actor, tenant_id) do
      {:ok, [_ | _] = executions} ->
        {ExchangeChanges.build(exchange, executions, tenant_id), executions}

      {:ok, []} ->
        {without_executions(exchange, actor, tenant_id, executions_may_arrive?(exchange)), []}

      {:error, error} ->
        Logger.error(
          "Failed to read the pipeline executions of exchange #{exchange_id} " <>
            "for its expanded row: #{inspect(error)}"
        )

        {without_executions(exchange, actor, tenant_id, true), []}
    end
  end

  defp changes(_exchange, _actor, _tenant_id), do: {nil, []}

  # The forwarded URL then comes from the upstream connection the request was
  # sent on, read as `actor` (`ExchangeChanges.build/4`).
  defp without_executions(exchange, actor, tenant_id, provisional?) do
    exchange
    |> ExchangeChanges.build([], tenant_id, actor: actor)
    |> Map.put(:pipeline_count, length(applied_pipeline_ids(exchange)))
    |> Map.put(:provisional?, provisional?)
  end

  defp applied_pipeline_ids(exchange) do
    case Map.get(exchange, :applied_pipeline_ids) do
      ids when is_list(ids) -> ids
      _ -> []
    end
  end

  # Executions may still be written for an exchange pipelines applied to
  # that was stored within the grace period.
  defp executions_may_arrive?(exchange) do
    applied_pipeline_ids(exchange) != [] and
      case stored_at(exchange) do
        %DateTime{} = at ->
          DateTime.diff(DateTime.utc_now(), at, :millisecond) < @executions_grace_ms

        nil ->
          false
      end
  end

  defp stored_at(exchange) do
    Enum.find_value([:created_at, :responded_at, :requested_at], fn field ->
      case Map.get(exchange, field) do
        %DateTime{} = at -> at
        _ -> nil
      end
    end)
  end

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
      :pipeline_id,
      :original_url,
      :transformed_url,
      :summary
    ])
    # The panel names the pipeline whose step answered.
    |> Ash.Query.load(pipeline: [:name])
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end
end
