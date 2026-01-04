defmodule ReactiveProxy.Testing.SnapshotBackfill do
  @moduledoc """
  One-time backfill of snapshots for existing tests.

  Tests created before the snapshot feature have `created_from_request_id`
  but no `source_exchange_snapshot`. This module backfills those snapshots
  from the linked exchanges (if they still exist).

  IMPORTANT: Run BEFORE the cutover migration while http_exchanges still
  contains the original data:

      # 1. Stop the app
      # 2. Run backfill:
      iex> ReactiveProxy.Testing.SnapshotBackfill.run()
      # 3. Then run cutover migration: mix ecto.migrate
      # 4. Then run data migration

  """

  require Logger

  alias ReactiveProxy.Testing.Test, as: ProxyTest
  alias ReactiveProxy.Testing.ExchangeSnapshot
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Repo

  import Ecto.Query

  @batch_size 100

  @doc """
  Runs the backfill for all tests missing snapshots.

  Returns {:ok, stats} with backfill statistics.
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts \\ []) do
    batch_size = Keyword.get(opts, :batch_size, @batch_size)

    Logger.info("Starting snapshot backfill", batch_size: batch_size)
    start_time = System.monotonic_time(:second)

    stats = backfill_all(batch_size, %{processed: 0, updated: 0, skipped: 0, errors: 0})

    elapsed = System.monotonic_time(:second) - start_time

    Logger.info("Snapshot backfill complete",
      processed: stats.processed,
      updated: stats.updated,
      skipped: stats.skipped,
      errors: stats.errors,
      elapsed_seconds: elapsed
    )

    {:ok, Map.put(stats, :elapsed_seconds, elapsed)}
  end

  @doc """
  Returns count of tests needing backfill.
  """
  @spec pending_count() :: {:ok, integer()} | {:error, term()}
  def pending_count do
    count =
      ProxyTest
      |> where([t], not is_nil(t.created_from_request_id))
      |> where([t], is_nil(t.source_exchange_snapshot) or t.source_exchange_snapshot == ^%{})
      |> Repo.aggregate(:count)

    {:ok, count}
  end

  # Private helpers

  defp backfill_all(batch_size, stats) do
    tests =
      ProxyTest
      |> where([t], not is_nil(t.created_from_request_id))
      |> where([t], is_nil(t.source_exchange_snapshot) or t.source_exchange_snapshot == ^%{})
      |> limit(^batch_size)
      |> Repo.all()

    if tests == [] do
      stats
    else
      new_stats = Enum.reduce(tests, stats, &backfill_test/2)
      backfill_all(batch_size, new_stats)
    end
  end

  defp backfill_test(test, stats) do
    stats = %{stats | processed: stats.processed + 1}

    case fetch_and_update(test) do
      :updated ->
        %{stats | updated: stats.updated + 1}

      :skipped ->
        %{stats | skipped: stats.skipped + 1}

      :error ->
        %{stats | errors: stats.errors + 1}
    end
  end

  defp fetch_and_update(test) do
    exchange_id = test.created_from_request_id

    case Ash.get(HttpExchange, exchange_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: test.tenant_id
         ) do
      {:ok, exchange} ->
        update_test_snapshot(test, exchange)

      {:error, %Ash.Error.Query.NotFound{}} ->
        Logger.debug("Exchange not found for test, skipping",
          test_id: test.id,
          exchange_id: exchange_id
        )

        :skipped

      {:error, reason} ->
        Logger.warning("Failed to fetch exchange for test",
          test_id: test.id,
          exchange_id: exchange_id,
          error: inspect(reason)
        )

        :error
    end
  end

  defp update_test_snapshot(test, exchange) do
    snapshot = ExchangeSnapshot.build_snapshot(exchange)

    case test
         |> Ash.Changeset.for_update(:update, %{
           source_exchange_snapshot: snapshot,
           source_exchange_snapshot_at: DateTime.utc_now()
         })
         |> Ash.update(actor: ReactiveProxy.SystemActor.new(), tenant: test.tenant_id) do
      {:ok, _updated} ->
        :updated

      {:error, reason} ->
        Logger.warning("Failed to update test snapshot",
          test_id: test.id,
          error: inspect(reason)
        )

        :error
    end
  end
end
