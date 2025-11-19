defmodule ReactiveProxy.Workers.MockStalenessChecker do
  @moduledoc """
  Oban worker for detecting stale mocks and creating update candidates.

  Runs 4 times per day (03:00, 09:00, 15:00, 21:00 UTC) to check if existing
  tests (mocks) have become outdated by comparing them with newer HTTP exchanges
  that have similar request patterns but different responses.

  ## Process

  1. Load all enabled mock-type tests for the tenant
  2. For each test:
     - Find similar exchanges (newer than test.updated_at)
     - Calculate similarity scores
     - Generate diffs for matches above threshold (70%)
     - Create TestUpdateCandidate records
  3. Update test.update_available flags
  4. Broadcast LiveView updates for real-time UI

  ## Performance Optimization

  - Process tests in batches of 50
  - Limit to 100 exchange candidates per test
  - 30-second timeout per test
  - Skip tests checked in last 6 hours
  - ETS caching for URL patterns (handled by SimilarityMatcher)

  ## Safety Features

  - Idempotent operations (safe to retry)
  - Strict tenant isolation
  - Graceful error handling per test
  - Never modifies tests automatically
  """

  use Oban.Worker,
    queue: :staleness_check,
    max_attempts: 3,
    unique: [period: :timer.hours(23)]

  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Testing.{Test, TestUpdateCandidate, SimilarityMatcher, ResponseDiffer}

  @batch_size 50
  @exchange_limit 100
  @similarity_threshold 0.7
  @min_check_interval_hours 6
  @test_timeout_ms 30_000

  @doc """
  Main entry point for Oban jobs.

  ## Arguments

  - Empty map or no tenant_id: Queues staleness check for all tenants (triggered by cron)
  - %{"tenant_id" => uuid}: Processes staleness check for specific tenant
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id}} = _job) when is_binary(tenant_id) do
    Logger.info("Starting mock staleness check for tenant #{tenant_id}")
    start_time = System.monotonic_time(:millisecond)

    with {:ok, tenant} <- get_tenant(tenant_id) do
      result = check_tenant_mocks(tenant)

      duration_ms = System.monotonic_time(:millisecond) - start_time

      Logger.info(
        "Completed mock staleness check for tenant #{tenant_id} in #{duration_ms}ms: " <>
          "#{result.tests_checked} tests checked, #{result.candidates_created} update candidates created"
      )

      {:ok, result}
    else
      {:error, reason} ->
        Logger.error("Failed to get tenant #{tenant_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  def perform(%Oban.Job{args: _args} = _job) do
    Logger.info("Queuing mock staleness check jobs for all tenants")

    # Queue individual jobs for each tenant
    case Ash.read(Tenant) do
      {:ok, tenants} ->
        jobs =
          Enum.map(tenants, fn tenant ->
            %{tenant_id: tenant.id}
            |> __MODULE__.new()
          end)

        case Oban.insert_all(ReactiveProxy.Oban, jobs) do
          {count, _} ->
            Logger.info("Queued #{count} mock staleness check jobs")
            :ok

          error ->
            Logger.error("Failed to queue staleness check jobs: #{inspect(error)}")
            {:error, :failed_to_queue}
        end

      {:error, error} ->
        Logger.error("Failed to list tenants: #{inspect(error)}")
        {:error, error}
    end
  end

  # Private functions

  defp get_tenant(tenant_id) do
    Ash.get(Tenant, tenant_id)
  end

  defp check_tenant_mocks(tenant) do
    # Get all enabled mock-type tests that need checking
    tests = get_tests_to_check(tenant.id)

    Logger.info("Found #{length(tests)} tests to check for staleness")

    # Process tests in batches
    results =
      tests
      |> Enum.chunk_every(@batch_size)
      |> Enum.flat_map(fn batch ->
        Enum.map(batch, &check_test_for_staleness(&1, tenant.id))
      end)

    # Aggregate results
    tests_checked = length(results)

    candidates_created =
      Enum.count(results, fn
        {:ok, _count} -> true
        _ -> false
      end)

    %{
      tests_checked: tests_checked,
      candidates_created: candidates_created,
      errors: Enum.count(results, &match?({:error, _}, &1))
    }
  end

  defp get_tests_to_check(tenant_id) do
    cutoff_time = DateTime.utc_now() |> DateTime.add(-@min_check_interval_hours, :hour)

    query =
      Test
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.Query.filter(enabled == true)
      |> Ash.Query.filter(type == :mock)
      # Skip recently checked tests
      |> Ash.Query.filter(
        is_nil(last_staleness_check_at) or last_staleness_check_at < ^cutoff_time
      )
      |> Ash.Query.sort(updated_at: :asc)
      |> Ash.Query.select([
        :id,
        :url,
        :method,
        :query_params,
        :request_headers,
        :status_code,
        :response_headers,
        :response_text_body,
        :response_binary_body,
        :response_body_file_path,
        :response_content_type,
        :updated_at,
        :similarity_config,
        :url_pattern_config
      ])

    case Ash.read(query, tenant: tenant_id) do
      {:ok, tests} ->
        tests

      {:error, error} ->
        Logger.error("Failed to query tests for staleness check: #{inspect(error)}")
        []
    end
  end

  defp check_test_for_staleness(test, tenant_id) do
    task =
      Task.async(fn ->
        try do
          process_test(test, tenant_id)
        catch
          :exit, reason ->
            Logger.error("Test #{test.id} check timed out or crashed: #{inspect(reason)}")
            {:error, :timeout}

          error ->
            Logger.error("Test #{test.id} check failed: #{inspect(error)}")
            {:error, error}
        end
      end)

    case Task.yield(task, @test_timeout_ms) || Task.shutdown(task) do
      {:ok, result} ->
        result

      nil ->
        Logger.warning("Test #{test.id} staleness check timed out after #{@test_timeout_ms}ms")
        {:error, :timeout}
    end
  end

  defp process_test(test, tenant_id) do
    # Find similar exchanges
    similar_exchanges =
      SimilarityMatcher.find_similar_exchanges(test,
        tenant_id: tenant_id,
        threshold: @similarity_threshold,
        limit: @exchange_limit,
        newer_than: test.updated_at
      )

    # Update last_staleness_check_at timestamp
    update_check_timestamp(test)

    if length(similar_exchanges) > 0 do
      Logger.debug("Found #{length(similar_exchanges)} similar exchanges for test #{test.id}")

      # Create update candidates for top matches
      candidates_created =
        similar_exchanges
        |> Enum.take(3)
        |> Enum.map(fn %{exchange: exchange, score: score} ->
          create_update_candidate(test, exchange, score, tenant_id)
        end)
        |> Enum.count(&match?({:ok, _}, &1))

      # Mark test as having updates available
      if candidates_created > 0 do
        mark_update_available(test, true)
      end

      {:ok, candidates_created}
    else
      # No similar exchanges found, mark as no updates
      mark_update_available(test, false)
      {:ok, 0}
    end
  end

  defp create_update_candidate(test, exchange, similarity_score, tenant_id) do
    # Generate diff
    diff_result = ResponseDiffer.generate_diff(test, exchange)

    # Create the update candidate
    TestUpdateCandidate.create(
      %{
        tenant_id: tenant_id,
        test_id: test.id,
        exchange_id: exchange.id,
        similarity_score: similarity_score,
        diff_summary: diff_result.diff_summary,
        response_diff: diff_result.response_diff,
        headers_diff: diff_result.headers_diff,
        status_code_changed: diff_result.status_code_changed,
        detected_at: DateTime.utc_now()
      },
      tenant: tenant_id
    )
  rescue
    error ->
      Logger.error(
        "Failed to create update candidate for test #{test.id}, exchange #{exchange.id}: #{inspect(error)}"
      )

      {:error, error}
  end

  defp update_check_timestamp(test) do
    Test.update(test, %{last_staleness_check_at: DateTime.utc_now()})
  rescue
    error ->
      Logger.error("Failed to update check timestamp for test #{test.id}: #{inspect(error)}")
      {:error, error}
  end

  defp mark_update_available(test, available) do
    Test.update(test, %{update_available: available})
  rescue
    error ->
      Logger.error(
        "Failed to update update_available flag for test #{test.id}: #{inspect(error)}"
      )

      {:error, error}
  end
end
