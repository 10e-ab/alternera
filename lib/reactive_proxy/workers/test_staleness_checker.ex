defmodule ReactiveProxy.Workers.TestStalenessChecker do
  @moduledoc """
  Oban worker for detecting stale tests and creating update candidates.

  Runs on an hourly cron tick to check if existing tests have become outdated
  by comparing them with newer HTTP exchanges that have similar request
  patterns but different responses. The effective per-test cadence is the
  tenant's `staleness_check_interval_hours` setting (default 4) — the hourly
  tick only sets the resolution, since recently checked tests are skipped.

  ## Licensing

  Staleness detection itself is free (the `:test_staleness` feature), running
  with the default tuning. The `:advanced_staleness` licensed feature (PRO by
  default) gates the extras: the *automated scheduled scan* — the empty-args
  cron fan-out, which no-ops when unlicensed — and tuning of the five
  `staleness_*` tenant settings (gated on `Accounts.Tenant`). The on-demand
  "Check Staleness" button enqueues a per-test job and runs on every tier.

  ## Process

  1. Load all enabled mock-type tests for the tenant
  2. For each test:
     - Find similar exchanges within the staleness window (default 24h),
       narrowed DB-side by URL and randomly sampled by SimilarityMatcher
     - Calculate similarity scores
     - Generate diffs for matches above the similarity threshold
     - Create TestUpdateCandidate records
  3. Update test.update_available flags
  4. Broadcast LiveView updates for real-time UI

  ## Tenant Settings

  The knobs below are per-tenant settings on `Accounts.Tenant` (editable via
  the tenant testing settings / `update_testing` action; tuning them away from
  the defaults requires the `:advanced_staleness` licensed feature). The module
  attributes only serve as fallbacks when no tenant record is available:

  - `staleness_sample_size` — max candidates created per test per check (10)
  - `staleness_similarity_threshold` — minimum similarity score (0.7)
  - `staleness_window_hours` — how far back to look for exchanges (24)
  - `staleness_check_interval_hours` — min hours between checks per test (4)
  - `staleness_max_pending_candidates` — pending-candidate cap per test (10)

  ## Scheduling

  The scheduled scan runs via the Oban cron entry configured in
  `config/runtime.exs`; the `TEST_STALENESS_CRON` env var overrides the default
  hourly tick (`0 * * * *`) and is validated at boot (invalid = fail fast).

  ## Performance Optimization

  - Process tests in batches of 50
  - 30-second timeout per test
  - Skip tests checked within the tenant's check interval

  ## Safety Features

  - Idempotent operations (safe to retry)
  - Strict tenant isolation
  - Graceful error handling per test
  - Never modifies tests automatically
  """

  # Uniqueness must fit inside the hourly cron tick: Oban counts COMPLETED
  # jobs within the period by default, so a period longer than the tick
  # silently swallows subsequent cron inserts (the old 23h period reduced the
  # nominal 4x/day schedule to ~once a day). 55 minutes still dedupes
  # duplicate inserts and same-tick pile-ups without eating the next tick.
  #
  # A bare `:period` integer is SECONDS, so `:timer.minutes(55)` was a 38-DAY
  # window in disguise and swallowed every cron insert after the first — this
  # scan last ran on the day the schedule was deployed. The unit tuple below
  # cannot be misread.
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: {55, :minutes}]

  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant

  alias ReactiveProxy.Testing.ResponseComparability, as: Comparability

  alias ReactiveProxy.Testing.{
    CandidateSweeper,
    IgnoreRuleMatcher,
    ResponseDiffer,
    SimilarityMatcher,
    Test,
    TestUpdateCandidate
  }

  @batch_size 50
  @test_timeout_ms 30_000

  # Fallbacks for the per-tenant staleness_* settings, used only when no
  # tenant record is available (e.g. tenant load failure on the per-test path).
  # These mirror the attribute defaults on Accounts.Tenant.
  @default_sample_size 10
  @default_similarity_threshold 0.7
  @default_window_hours 24
  @default_check_interval_hours 4
  @default_max_pending_candidates 10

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
  # requires the `:advanced_staleness` licensed feature (PRO by default; the
  # same feature gates tuning of the five staleness_* tenant settings). On-demand
  # checks stay free: the manual "Check Staleness" button enqueues a per-test
  # job (handled by the clause above), so it never reaches here. The top-level
  # `perform/1` gate still lets an operator kill the whole feature via
  # `config :reactive_proxy, :features, %{test_staleness: false}`.
  defp do_perform(%Oban.Job{args: _args}) do
    if ReactiveProxy.Licensing.feature_enabled?(:advanced_staleness) do
      queue_all_tenant_jobs()
    else
      Logger.info("Scheduled staleness scan skipped: automated scanning is not licensed")
      {:ok, %{skipped: true, reason: :scheduled_scan_requires_pro}}
    end
  end

  defp queue_all_tenant_jobs do
    Logger.info("Queuing mock staleness check jobs for all tenants")

    # Queue individual jobs for each tenant
    case Ash.read(Tenant, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, tenants} ->
        jobs = Enum.map(tenants, fn tenant -> __MODULE__.new(%{tenant_id: tenant.id}) end)

        # Two defects lived here. The instance is supervised under Oban's
        # default name (config/config.exs sets no `:name`), so naming
        # `ReactiveProxy.Oban` raised instead of enqueuing; and `insert_all/1`
        # returns a LIST of jobs, not Ecto's `{count, rows}`, so even the
        # success path fell through to the error branch. Neither surfaced,
        # because the uniqueness bug above meant this was never reached.
        insert_all_tenant_jobs(jobs)

      {:error, error} ->
        Logger.error("Failed to list tenants: #{inspect(error)}")
        {:error, error}
    end
  end

  defp insert_all_tenant_jobs(jobs) do
    inserted = Oban.insert_all(jobs)
    Logger.info("Queued #{length(inserted)} mock staleness check jobs")
    :ok
  rescue
    error ->
      Logger.error("Failed to queue staleness check jobs: #{Exception.message(error)}")

      {:error, :failed_to_queue}
  end

  # Private functions

  defp get_tenant(tenant_id) do
    Ash.get(Tenant, tenant_id, actor: ReactiveProxy.SystemActor.new())
  end

  @doc """
  The staleness tuning actually in force for a tenant.

  The `staleness_*` attributes belong to the licensed `:advanced_staleness`
  feature. When that feature is disabled, checks run with the defaults
  regardless of values stored while the tenant was licensed — otherwise a
  downgraded tenant's manual checks would keep using licensed tuning the gate
  no longer lets them see or change (same contract as
  `Tenant.effective_partition_interval/1`). Also falls back to the defaults
  when no tenant record is available.
  """
  def effective_staleness_settings(nil) do
    %{
      sample_size: @default_sample_size,
      threshold: @default_similarity_threshold,
      window_hours: @default_window_hours,
      check_interval_hours: @default_check_interval_hours,
      max_pending: @default_max_pending_candidates
    }
  end

  def effective_staleness_settings(%Tenant{} = tenant) do
    # The `||` guards only matter for structs built in tests — the attributes
    # are NOT NULL with defaults.
    if ReactiveProxy.Licensing.feature_enabled?(:advanced_staleness) do
      %{
        sample_size: tenant.staleness_sample_size || @default_sample_size,
        threshold: tenant.staleness_similarity_threshold || @default_similarity_threshold,
        window_hours: tenant.staleness_window_hours || @default_window_hours,
        check_interval_hours:
          tenant.staleness_check_interval_hours || @default_check_interval_hours,
        max_pending: tenant.staleness_max_pending_candidates || @default_max_pending_candidates
      }
    else
      effective_staleness_settings(nil)
    end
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
    tests = get_tests_to_check(tenant.id, effective_staleness_settings(tenant))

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

  defp get_tests_to_check(tenant_id, settings) do
    cutoff_time = DateTime.utc_now() |> DateTime.add(-settings.check_interval_hours, :hour)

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
    settings = effective_staleness_settings(tenant)

    # Retire whatever the rules already cover before counting: a candidate a
    # rule has since answered must not occupy a pending slot, keep the update
    # badge lit, or block this run against `max_pending`.
    CandidateSweeper.sweep_test(test, tenant_id, tenant)

    # Skip if we already have enough pending candidates for this test
    pending_count = count_pending_candidates(test.id, tenant_id)

    if pending_count >= settings.max_pending do
      Logger.debug(
        "Skipping staleness check for test #{test.id} - already has #{pending_count} pending candidates"
      )

      update_check_timestamp(test)
      mark_update_available(test, true)
      {:ok, 0}
    else
      do_process_test(test, tenant_id, tenant, pending_count, settings)
    end
  end

  defp do_process_test(test, tenant_id, tenant, pending_count, settings) do
    # Look for exchanges within the tenant's staleness window
    newer_than = DateTime.utc_now() |> DateTime.add(-settings.window_hours, :hour)

    # Only fetch as many as we can still create
    remaining_slots = settings.max_pending - pending_count
    fetch_limit = min(settings.sample_size, remaining_slots)

    rules = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)

    # Find similar exchanges (randomly sampled across the window by the matcher)
    # plus the status histogram behind them. Exchanges outside the test's own
    # status class are already gone: a 500 answering a request this mock
    # records as a 200 is an incident or a mismatched request, never a newer
    # version of the response.
    analysis =
      SimilarityMatcher.analyze(test,
        tenant_id: tenant_id,
        threshold: settings.threshold,
        limit: fetch_limit,
        newer_than: newer_than
      )

    # Update last_staleness_check_at timestamp
    update_check_timestamp(test)

    # The status question comes first and stands on its own. Until it is
    # answered, the exchanges carrying the other status contribute no body or
    # header candidates - see `ResponseComparability`.
    status_findings = record_status_finding(test, tenant_id, rules, analysis, settings)

    similar_exchanges =
      Enum.filter(analysis.matches, fn %{exchange: exchange} ->
        Comparability.statuses_comparable?(test.status_code, exchange.status_code, rules)
      end)

    if similar_exchanges != [] do
      Logger.debug("Found #{length(similar_exchanges)} similar exchanges for test #{test.id}")

      # Create update candidates for all matches (the matcher samples down to
      # fetch_limit, so this can never exceed the pending-candidate cap)
      results =
        Enum.map(similar_exchanges, fn %{exchange: exchange, score: score} ->
          create_update_candidate(test, exchange, score, tenant_id, tenant, rules)
        end)

      candidates_created = Enum.count(results, &match?({:ok, _}, &1)) + status_findings

      refresh_update_available(test, tenant_id)

      {:ok, candidates_created}
    else
      refresh_update_available(test, tenant_id)

      {:ok, status_findings}
    end
  end

  # The status question, raised once per test rather than once per exchange.
  #
  # A mock records one status. When matching traffic in the same class comes
  # back with a different one, the operator has a single decision to make - has
  # the endpoint moved, or are both outcomes the same thing? - and the counts
  # are the evidence for it. Answering it is what unlocks body and header
  # comparison for those exchanges.
  #
  # Returns the number of NEW findings (0 or 1) so a refresh of an existing
  # one does not inflate the run's "candidates created".
  defp record_status_finding(test, tenant_id, rules, analysis, settings) do
    case drifted_statuses(test, rules, analysis) do
      [] ->
        0

      drifted ->
        store_status_finding(test, tenant_id, drifted, analysis, settings)
    end
  end

  # Statuses worth asking about: same class as the test (other classes were
  # dropped as sources entirely), different from what the test records, and not
  # already declared equivalent by the test's or tenant's rules.
  defp drifted_statuses(test, rules, analysis) do
    analysis.status_counts
    |> Enum.filter(fn {status, _count} ->
      status != test.status_code and
        Comparability.sourceable?(test.status_code, status) and
        not Comparability.statuses_comparable?(test.status_code, status, rules)
    end)
    |> Enum.sort_by(fn {_status, count} -> count end, :desc)
  end

  defp store_status_finding(test, tenant_id, drifted, analysis, settings) do
    {dominant, _count} = hd(drifted)
    summary = status_finding_summary(test, analysis, settings)

    case pending_status_finding(test.id, tenant_id) do
      nil ->
        create_status_finding(test, tenant_id, dominant, analysis, summary)

      existing ->
        refresh_status_finding(existing, tenant_id, summary)
        0
    end
  end

  defp status_finding_summary(test, analysis, settings) do
    %{
      "comparison" => "status_only",
      "recorded_status" => test.status_code,
      "observed" => Map.new(analysis.status_counts, fn {code, n} -> {to_string(code), n} end),
      "examined" => analysis.examined,
      "window_hours" => settings.window_hours
    }
  end

  defp create_status_finding(test, tenant_id, dominant, analysis, summary) do
    case Map.get(analysis.status_examples, dominant) do
      nil ->
        0

      exchange ->
        params = %{
          tenant_id: tenant_id,
          test_id: test.id,
          exchange_id: exchange.id,
          similarity_score: 1.0,
          diff_summary: summary,
          response_diff: nil,
          headers_diff: %{},
          status_code_changed: true,
          detected_at: DateTime.utc_now()
        }

        case TestUpdateCandidate.create(params, tenant: tenant_id) do
          {:ok, _} ->
            Logger.info(
              "Recorded status finding for test #{test.id}: records #{test.status_code}, " <>
                "observed #{inspect(analysis.status_counts)}"
            )

            1

          {:error, error} ->
            Logger.error("Failed to record status finding for test #{test.id}: #{inspect(error)}")
            0
        end
    end
  end

  # The evidence grows between runs, so the counts on the open finding are kept
  # current rather than frozen at first detection - "1 of 60" and "55 of 60" ask
  # for very different answers.
  defp refresh_status_finding(candidate, tenant_id, summary) do
    if candidate.diff_summary == summary do
      :ok
    else
      case TestUpdateCandidate.update(candidate, %{diff_summary: summary},
             tenant: tenant_id,
             authorize?: false
           ) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error("Failed to refresh status finding #{candidate.id}: #{inspect(error)}")

          :error
      end
    end
  end

  defp pending_status_finding(test_id, tenant_id) do
    import Ecto.Query

    ReactiveProxy.Repo.one(
      from(c in ReactiveProxy.Testing.TestUpdateCandidate,
        where:
          c.test_id == ^test_id and c.tenant_id == ^tenant_id and
            is_nil(c.applied_at) and is_nil(c.dismissed_at) and
            fragment("? ->> 'comparison' = 'status_only'", c.diff_summary),
        order_by: [desc: c.detected_at],
        limit: 1
      )
    )
  end

  # Decide the flag from a FRESH count, never from the `pending_count` captured
  # at the top of the run. That value is read before any candidate is created,
  # so a repeated or concurrent check — which creates nothing new because the
  # candidate already exists — would otherwise clear `update_available` while a
  # candidate is still pending, making the "Updates Available" section vanish on
  # the second press of "Check staleness".
  defp refresh_update_available(test, tenant_id) do
    mark_update_available(test, count_pending_candidates(test.id, tenant_id) > 0)
  end

  defp create_update_candidate(test, exchange, similarity_score, tenant_id, tenant, rules) do
    if candidate_exists?(test.id, exchange.id, tenant_id) do
      Logger.debug(
        "Skipping update candidate for test #{test.id}, exchange #{exchange.id} - candidate already exists"
      )

      {:skipped, :already_exists}
    else
      diff_result = ResponseDiffer.generate_diff(test, exchange, rules)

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
      not ResponseDiffer.has_changes?(diff_result) ->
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
