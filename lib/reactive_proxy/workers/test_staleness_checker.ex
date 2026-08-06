defmodule ReactiveProxy.Workers.TestStalenessChecker do
  @moduledoc """
  Oban worker for detecting stale tests and creating update candidates.

  Runs 4 times per day (03:00, 09:00, 15:00, 21:00 UTC) to check if existing
  tests have become outdated by comparing them with newer HTTP exchanges
  that have similar request patterns but different responses.

  ## Licensing

  Staleness detection itself is free (the `:test_staleness` feature). Only the
  *automated scheduled scan* — the empty-args cron fan-out — is PRO-gated: it
  no-ops on non-PRO installs. The on-demand "Check Staleness" button enqueues a
  per-test job and runs on every tier.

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
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :timer.hours(23)]

  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant

  alias ReactiveProxy.Testing.{
    IgnoreRuleMatcher,
    ResponseDiffer,
    SimilarityMatcher,
    Test,
    TestUpdateCandidate
  }

  @batch_size 50
  @exchange_limit 10
  @similarity_threshold 0.7
  @min_check_interval_hours 6
  @test_timeout_ms 30_000
  @max_pending_candidates 10

  @doc """
  Main entry point for Oban jobs.

  ## Arguments

  - Empty map or no tenant_id: Queues staleness check for all tenants (triggered by cron)
  - %{"tenant_id" => uuid}: Processes staleness check for specific tenant
  """
  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    # Skip on Free tier. Return a tagged `{:ok, _}` (not a bare `:ok`) so callers
    # that pattern-match `{:ok, result}` / `{:error, _}` — e.g. the manual
    # "Check Staleness" handler in TestsListTab — don't hit a CaseClauseError.
    if ReactiveProxy.Licensing.feature_enabled?(:test_staleness) do
      do_perform(job)
    else
      {:ok, %{skipped: true, reason: :feature_not_enabled}}
    end
  end

  defp do_perform(%Oban.Job{args: %{"tenant_id" => tenant_id, "test_id" => test_id}})
       when is_binary(tenant_id) and is_binary(test_id) do
    Logger.info("Starting mock staleness check for test #{test_id} in tenant #{tenant_id}")
    start_time = System.monotonic_time(:millisecond)

    # Load tenant for tenant-level ignore rules
    tenant =
      case get_tenant(tenant_id) do
        {:ok, t} ->
          t

        {:error, reason} ->
          Logger.warning(
            "[StalenessChecker] Failed to load tenant #{tenant_id}: #{inspect(reason)}"
          )

          nil
      end

    result = check_single_test(test_id, tenant_id, tenant)

    duration_ms = System.monotonic_time(:millisecond) - start_time

    # Broadcast result to LiveView (even if there was an error)
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      "tenant:#{tenant_id}:tests",
      {:staleness_check_complete, test_id, result}
    )

    Logger.info(
      "Completed mock staleness check for test #{test_id} in #{duration_ms}ms: " <>
        "#{result.candidates_created} update candidates created"
    )

    {:ok, result}
  end

  defp do_perform(%Oban.Job{args: %{"tenant_id" => tenant_id}}) when is_binary(tenant_id) do
    Logger.info("Starting mock staleness check for tenant #{tenant_id}")
    start_time = System.monotonic_time(:millisecond)

    case get_tenant(tenant_id) do
      {:ok, tenant} ->
        result = check_tenant_mocks(tenant)

        duration_ms = System.monotonic_time(:millisecond) - start_time

        Logger.info(
          "Completed mock staleness check for tenant #{tenant_id} in #{duration_ms}ms: " <>
            "#{result.tests_checked} tests checked, #{result.candidates_created} update candidates created"
        )

        {:ok, result}

      {:error, reason} ->
        Logger.error("Failed to get tenant #{tenant_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # The scheduled fan-out (the empty-args cron job) is the AUTOMATED scanner and
  # is PRO-only. On-demand checks stay free: the manual "Check Staleness" button
  # enqueues a per-test job (handled by the clause above), so it never reaches
  # here. The top-level `perform/1` gate still lets an operator kill the whole
  # feature via `config :reactive_proxy, :features, %{test_staleness: false}`.
  defp do_perform(%Oban.Job{args: _args}) do
    if ReactiveProxy.Licensing.pro?() do
      queue_all_tenant_jobs()
    else
      Logger.info("Scheduled staleness scan skipped: automated scanning requires PRO")
      {:ok, %{skipped: true, reason: :scheduled_scan_requires_pro}}
    end
  end

  defp queue_all_tenant_jobs do
    Logger.info("Queuing mock staleness check jobs for all tenants")

    # Queue individual jobs for each tenant
    case Ash.read(Tenant, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, tenants} ->
        jobs = Enum.map(tenants, fn tenant -> __MODULE__.new(%{tenant_id: tenant.id}) end)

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
    Ash.get(Tenant, tenant_id, actor: ReactiveProxy.SystemActor.new())
  end

  defp check_single_test(test_id, tenant_id, tenant) do
    # Load the specific test using Ash.get (more reliable than query filters)
    case Ash.get(Test, test_id, tenant: tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, test} ->
        # Check if test is a mock (staleness check only applies to mocks)
        if test.type == :mock do
          # Check this specific test for staleness
          result = check_test_for_staleness(test, tenant_id, tenant)

          case result do
            {:ok, count} ->
              %{candidates_created: count, test_found: true}

            {:error, _} ->
              %{candidates_created: 0, test_found: true, error: true}
          end
        else
          Logger.warning("Test #{test_id} not eligible for staleness check (type: #{test.type})")
          %{candidates_created: 0, test_found: false}
        end

      {:error, %Ash.Error.Query.NotFound{}} ->
        Logger.warning("Test #{test_id} not found")
        %{candidates_created: 0, test_found: false}

      {:error, error} ->
        Logger.error("Failed to load test #{test_id}: #{inspect(error)}")
        %{candidates_created: 0, test_found: false, error: true}
    end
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
        Enum.map(batch, &check_test_for_staleness(&1, tenant.id, tenant))
      end)

    # Aggregate results
    tests_checked = length(results)

    candidates_created = Enum.sum(for {:ok, count} <- results, do: count)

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
        :tenant_id,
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
        :url_pattern_config,
        :ignored_diff_patterns
      ])

    case Ash.read(query, tenant: tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, tests} ->
        tests

      {:error, error} ->
        Logger.error("Failed to query tests for staleness check: #{inspect(error)}")
        []
    end
  end

  defp check_test_for_staleness(test, tenant_id, tenant) do
    task =
      Task.async(fn ->
        try do
          process_test(test, tenant_id, tenant)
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

  defp process_test(test, tenant_id, tenant) do
    # Skip if we already have enough pending candidates for this test
    pending_count = count_pending_candidates(test.id, tenant_id)

    if pending_count >= @max_pending_candidates do
      Logger.debug(
        "Skipping staleness check for test #{test.id} - already has #{pending_count} pending candidates"
      )

      update_check_timestamp(test)
      mark_update_available(test, true)
      {:ok, 0}
    else
      do_process_test(test, tenant_id, tenant, pending_count)
    end
  end

  defp do_process_test(test, tenant_id, tenant, pending_count) do
    # Look for exchanges from the last 24 hours
    newer_than = DateTime.utc_now() |> DateTime.add(-24, :hour)

    # Only fetch as many as we can still create
    remaining_slots = @max_pending_candidates - pending_count
    fetch_limit = min(@exchange_limit, remaining_slots)

    # Find similar exchanges
    similar_exchanges =
      SimilarityMatcher.find_similar_exchanges(test,
        tenant_id: tenant_id,
        threshold: @similarity_threshold,
        limit: fetch_limit,
        newer_than: newer_than
      )

    # Update last_staleness_check_at timestamp
    update_check_timestamp(test)

    if similar_exchanges != [] do
      Logger.debug("Found #{length(similar_exchanges)} similar exchanges for test #{test.id}")

      # Create update candidates for all matches (already limited by fetch_limit)
      results =
        Enum.map(similar_exchanges, fn %{exchange: exchange, score: score} ->
          create_update_candidate(test, exchange, score, tenant_id, tenant)
        end)

      candidates_created = Enum.count(results, &match?({:ok, _}, &1))

      # Mark test as having updates available based on whether pending candidates actually exist
      if candidates_created > 0 or pending_count > 0 do
        mark_update_available(test, true)
      else
        mark_update_available(test, false)
      end

      {:ok, candidates_created}
    else
      # No similar exchanges found - check existing pending candidates
      if pending_count > 0 do
        mark_update_available(test, true)
      else
        mark_update_available(test, false)
      end

      {:ok, 0}
    end
  end

  defp create_update_candidate(test, exchange, similarity_score, tenant_id, tenant) do
    if candidate_exists?(test.id, exchange.id, tenant_id) do
      Logger.debug(
        "Skipping update candidate for test #{test.id}, exchange #{exchange.id} - candidate already exists"
      )

      {:skipped, :already_exists}
    else
      diff_result = ResponseDiffer.generate_diff(test, exchange)

      evaluate_and_store_candidate(
        test,
        exchange,
        diff_result,
        similarity_score,
        tenant_id,
        tenant
      )
    end
  rescue
    error ->
      Logger.error(
        "Failed to create update candidate for test #{test.id}, exchange #{exchange.id}: #{inspect(error)}"
      )

      {:error, error}
  end

  defp evaluate_and_store_candidate(
         test,
         exchange,
         diff_result,
         similarity_score,
         tenant_id,
         tenant
       ) do
    cond do
      not diff_has_changes?(diff_result) ->
        Logger.debug(
          "Skipping update candidate for test #{test.id}, exchange #{exchange.id} - no actual changes detected"
        )

        {:skipped, :no_changes}

      IgnoreRuleMatcher.should_ignore_candidate?(test, diff_result, tenant) ->
        Logger.debug(
          "Skipping update candidate for test #{test.id}, exchange #{exchange.id} - all changes covered by ignore rules"
        )

        {:skipped, :ignored_by_rules}

      identical_diff_exists?(test.id, tenant_id, diff_result) ->
        Logger.debug(
          "Skipping update candidate for test #{test.id}, exchange #{exchange.id} - identical diff already pending"
        )

        {:skipped, :duplicate_diff}

      true ->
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
    end
  end

  defp diff_has_changes?(diff_result) do
    has_body =
      diff_result.response_diff != nil and
        diff_result.response_diff != "" and
        (String.contains?(diff_result.response_diff, ["\n+ ", "\n- "]) or
           String.starts_with?(diff_result.response_diff, ["+ ", "- "]))

    has_headers = diff_result.headers_diff != nil and diff_result.headers_diff != %{}
    has_status = diff_result.status_code_changed == true

    has_body or has_headers or has_status
  end

  # Check if a candidate already exists for this test+exchange pair
  # (either pending, applied, or dismissed - we don't want to suggest the same exchange twice)
  defp candidate_exists?(test_id, exchange_id, tenant_id) do
    import Ecto.Query

    ReactiveProxy.Repo.exists?(
      from(c in ReactiveProxy.Testing.TestUpdateCandidate,
        where:
          c.test_id == ^test_id and
            c.exchange_id == ^exchange_id and
            c.tenant_id == ^tenant_id
      )
    )
  end

  # Check if a pending candidate with an identical diff_summary already exists for this test.
  # This prevents duplicate "Changes: Body" entries when multiple exchanges produce the same diff.
  # We compare diff_summary (a stable JSON map) rather than response_diff (text that may be
  # normalized differently when stored in the database).
  defp identical_diff_exists?(test_id, tenant_id, diff_result) do
    import Ecto.Query

    diff_summary = diff_result.diff_summary
    status_changed = diff_result.status_code_changed == true

    return_early =
      diff_summary == nil or diff_summary == %{}

    if return_early do
      false
    else
      # Use JSONB comparison in Postgres for exact match on diff_summary
      ReactiveProxy.Repo.exists?(
        from(c in ReactiveProxy.Testing.TestUpdateCandidate,
          where:
            c.test_id == ^test_id and
              c.tenant_id == ^tenant_id and
              is_nil(c.applied_at) and
              is_nil(c.dismissed_at) and
              c.status_code_changed == ^status_changed and
              fragment("?::jsonb = ?::jsonb", c.diff_summary, ^diff_summary)
        )
      )
    end
  end

  defp count_pending_candidates(test_id, tenant_id) do
    import Ecto.Query

    ReactiveProxy.Repo.aggregate(
      from(c in ReactiveProxy.Testing.TestUpdateCandidate,
        where:
          c.test_id == ^test_id and
            c.tenant_id == ^tenant_id and
            is_nil(c.applied_at) and
            is_nil(c.dismissed_at)
      ),
      :count
    )
  end

  defp update_check_timestamp(test) do
    case Test.update(test, %{last_staleness_check_at: DateTime.utc_now()},
           tenant: test.tenant_id,
           actor: ReactiveProxy.SystemActor.new()
         ) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("Failed to update check timestamp for test #{test.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp mark_update_available(test, available) do
    case Test.update(test, %{update_available: available},
           tenant: test.tenant_id,
           actor: ReactiveProxy.SystemActor.new()
         ) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to update update_available flag for test #{test.id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end
