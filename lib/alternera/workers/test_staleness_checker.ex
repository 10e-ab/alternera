defmodule Alternera.Workers.TestStalenessChecker do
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

  alias Alternera.Accounts.Tenant

  alias Alternera.Testing.ResponseComparability, as: Comparability

  alias Alternera.Testing.{
    BodyPaths,
    CandidateSweeper,
    DismissedChanges,
    IgnoreRuleMatcher,
    PipelineTest,
    PipelineTestStub,
    ResponseDiffer,
    SimilarityMatcher,
    StalenessOwner,
    StubDiff,
    StubView,
    Test,
    TestFromExchange,
    TestUpdateCandidate
  }

  @batch_size 50
  @test_timeout_ms 30_000

  # Body-sample ceiling for the drift finding (contract §5.1): at most this
  # many drift-pool response bodies are fetched and analyzed per test per run.
  @drift_body_sample_cap 50
  # Of those, this many slots always go to the newest evidence.
  @drift_newest_bias_slots 2

  # What a drift finding records about its representative sample; kept on
  # every refresh, since the finding keeps that exchange.
  @representative_keys ~w(representative_reason representative_via representative_endpoint)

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
  - %{"tenant_id" => uuid, "test_id" => uuid}: one mock, on demand
  - %{"tenant_id" => uuid, "pipeline_test_id" => uuid}: one pipeline test's
    stubs, on demand (spec 067 S7, `check_pipeline_test/2`)

  A tenant switches either kind off with `mock_staleness_enabled` or
  `pipeline_test_staleness_enabled`: its scan then skips that kind, and an
  on-demand check of it returns `disabled: true` having checked nothing.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    # Skip on Free tier. Return a tagged `{:ok, _}` (not a bare `:ok`) so callers
    # that pattern-match `{:ok, result}` / `{:error, _}` — e.g. the manual
    # "Check Staleness" handler in TestsListTab — don't hit a CaseClauseError.
    if Alternera.Licensing.feature_enabled?(:test_staleness) do
      do_perform(job)
    else
      {:ok, %{skipped: true, reason: :feature_not_enabled}}
    end
  end

  defp do_perform(%Oban.Job{
         args: %{"tenant_id" => tenant_id, "pipeline_test_id" => pipeline_test_id}
       })
       when is_binary(tenant_id) and is_binary(pipeline_test_id) do
    {:ok, check_pipeline_test(pipeline_test_id, tenant_id)}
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

    result =
      if kind_enabled?(tenant, :mocks) do
        check_single_test(test_id, tenant_id, tenant)
      else
        Logger.info(
          "Mock staleness checks are off for tenant #{tenant_id}; #{test_id} not checked"
        )

        %{candidates_created: 0, test_found: true, disabled: true}
      end

    duration_ms = System.monotonic_time(:millisecond) - start_time

    # Broadcast result to LiveView (even if there was an error)
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      "tenant:#{tenant_id}:tests",
      {:staleness_check_complete, test_id, result}
    )

    Logger.info(
      "Completed mock staleness check for test #{test_id} in #{duration_ms}ms: " <>
        "#{result.candidates_created} update candidates created, " <>
        "#{Map.get(result, :hidden_by_dismissal, 0)} hidden by earlier dismissals"
    )

    {:ok, result}
  end

  defp do_perform(%Oban.Job{args: %{"tenant_id" => tenant_id}}) when is_binary(tenant_id) do
    Logger.info("Starting mock staleness check for tenant #{tenant_id}")
    start_time = System.monotonic_time(:millisecond)

    case get_tenant(tenant_id) do
      {:ok, tenant} ->
        finish_tenant_scan(check_tenant_mocks(tenant), tenant_id, start_time)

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
  # `config :alternera, :features, %{test_staleness: false}`.
  defp do_perform(%Oban.Job{args: _args}) do
    if Alternera.Licensing.feature_enabled?(:advanced_staleness) do
      queue_all_tenant_jobs()
    else
      Logger.info("Scheduled staleness scan skipped: automated scanning is not licensed")
      {:ok, %{skipped: true, reason: :scheduled_scan_requires_pro}}
    end
  end

  defp finish_tenant_scan({:ok, result}, tenant_id, start_time) do
    duration_ms = System.monotonic_time(:millisecond) - start_time

    Logger.info(
      "Completed staleness check for tenant #{tenant_id} in #{duration_ms}ms: " <>
        "#{result.tests_checked} mocks and #{Map.get(result, :stubs_checked, 0)} pipeline test " <>
        "stubs checked, #{result.candidates_created} update candidates created, " <>
        "#{result.hidden_by_dismissal} hidden by earlier dismissals, #{result.errors} not checked"
    )

    {:ok, result}
  end

  # The listing query already logged the cause; failing the job is what makes
  # it visible as work, and Oban retries it.
  defp finish_tenant_scan({:error, reason}, tenant_id, _start_time) do
    Logger.error("Mock staleness check for tenant #{tenant_id} could not list its tests")
    {:error, reason}
  end

  defp queue_all_tenant_jobs do
    Logger.info("Queuing mock staleness check jobs for all tenants")

    # Queue individual jobs for each tenant
    case Ash.read(Tenant, actor: Alternera.SystemActor.new()) do
      {:ok, tenants} ->
        # None for a tenant that does not use Tests (`Alternera.TenantFeatures`).
        tenants = Enum.reject(tenants, &("tests" in &1.features_off))
        jobs = Enum.map(tenants, fn tenant -> __MODULE__.new(%{tenant_id: tenant.id}) end)

        # Two defects lived here. The instance is supervised under Oban's
        # default name (config/config.exs sets no `:name`), so naming
        # `Alternera.Oban` raised instead of enqueuing; and `insert_all/1`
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
    Ash.get(Tenant, tenant_id, actor: Alternera.SystemActor.new())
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
    if Alternera.Licensing.feature_enabled?(:advanced_staleness) do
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

  @doc """
  Checks one pipeline test's stubs for staleness, now (spec 067 S7,
  FR-042 to FR-046): its upstream stub and its call stubs, each read as a
  mock (`Testing.StubView`). Free, as a mock's on-demand check is; the
  caller checks `test_staleness`. Broadcasts
  `{:pipeline_test_staleness_complete, pipeline_test_id, result}` on
  `"pipeline_tests:<tenant_id>"` and returns the result:
  `%{candidates_created, hidden_by_dismissal, stubs_checked, test_found}`,
  with `disabled: true` and nothing checked when the tenant switched
  pipeline test checks off (`pipeline_test_staleness_enabled`).
  """
  @spec check_pipeline_test(String.t(), String.t()) :: map()
  def check_pipeline_test(pipeline_test_id, tenant_id) do
    tenant =
      case get_tenant(tenant_id) do
        {:ok, tenant} ->
          tenant

        {:error, reason} ->
          Logger.warning(
            "[StalenessChecker] Failed to load tenant #{tenant_id}: #{inspect(reason)}"
          )

          nil
      end

    result =
      if kind_enabled?(tenant, :pipeline_tests) do
        check_pipeline_test_stubs(pipeline_test_id, tenant_id, tenant)
      else
        Logger.info(
          "Pipeline test staleness checks are off for tenant #{tenant_id}; " <>
            "#{pipeline_test_id} not checked"
        )

        %{
          candidates_created: 0,
          hidden_by_dismissal: 0,
          stubs_checked: 0,
          errors: 0,
          test_found: true,
          disabled: true
        }
      end

    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      "pipeline_tests:#{tenant_id}",
      {:pipeline_test_staleness_complete, pipeline_test_id, result}
    )

    result
  end

  defp check_pipeline_test_stubs(pipeline_test_id, tenant_id, tenant) do
    case Ash.get(PipelineTest, pipeline_test_id,
           tenant: tenant_id,
           actor: Alternera.SystemActor.new(),
           load: :stubs
         ) do
      {:ok, test} ->
        test |> stub_views() |> check_stubs(tenant_id, tenant) |> Map.put(:test_found, true)

      {:error, error} ->
        Logger.error("Failed to load pipeline test #{pipeline_test_id}: #{inspect(error)}")

        %{
          candidates_created: 0,
          hidden_by_dismissal: 0,
          stubs_checked: 0,
          errors: 0,
          test_found: false
        }
    end
  end

  defp stub_views(%PipelineTest{} = test) do
    for stub <- List.wrap(test.stubs), StubView.checkable?(stub), do: StubView.new(stub, test)
  end

  defp check_stubs(views, tenant_id, tenant) do
    results = Enum.map(views, &check_test_for_staleness(&1, tenant_id, tenant))

    %{
      stubs_checked: Enum.count(results, &match?({:ok, _}, &1)),
      candidates_created: Enum.sum(for {:ok, %{created: count}} <- results, do: count),
      hidden_by_dismissal: Enum.sum(for {:ok, %{hidden: count}} <- results, do: count),
      errors: Enum.count(results, &match?({:error, _}, &1))
    }
  end

  # The scheduled scan's stubs (`advanced_staleness`, as for mocks): those of
  # enabled pipeline tests not checked within the check interval. Listed by
  # id, then loaded and checked in batches, as the mocks are.
  defp check_tenant_stubs(tenant, settings) do
    cutoff_time = DateTime.utc_now() |> DateTime.add(-settings.check_interval_hours, :hour)

    query =
      PipelineTestStub
      |> Ash.Query.filter(
        is_nil(last_staleness_check_at) or last_staleness_check_at < ^cutoff_time
      )
      |> Ash.Query.filter(
        pipeline_test.enabled == true and is_nil(pipeline_test.request_draft_id)
      )
      |> Ash.Query.select([:id])

    case Ash.read(query, tenant: tenant.id, actor: Alternera.SystemActor.new()) do
      {:ok, stubs} ->
        stubs
        |> Enum.map(& &1.id)
        |> Enum.chunk_every(@batch_size)
        |> Enum.map(&check_stub_batch(&1, tenant))
        |> Enum.reduce(
          %{stubs_checked: 0, candidates_created: 0, hidden_by_dismissal: 0, errors: 0},
          &Map.merge(&2, &1, fn _key, a, b -> a + b end)
        )

      {:error, error} ->
        Logger.error(
          "Failed to query pipeline test stubs for staleness check for tenant #{tenant.id}: " <>
            "#{inspect(error)}"
        )

        %{stubs_checked: 0, candidates_created: 0, hidden_by_dismissal: 0, errors: 1}
    end
  end

  # The id list is a snapshot, so the batch asserts again that the test is
  # enabled, as `load_test_batch/2` does for mocks.
  defp check_stub_batch(ids, tenant) do
    query =
      PipelineTestStub
      |> Ash.Query.filter(id in ^ids and pipeline_test.enabled == true)
      |> Ash.Query.load(:pipeline_test)

    case Ash.read(query, tenant: tenant.id, actor: Alternera.SystemActor.new()) do
      {:ok, stubs} ->
        stubs
        |> Enum.filter(&StubView.checkable?/1)
        |> Enum.map(&StubView.new(&1, &1.pipeline_test))
        |> check_stubs(tenant.id, tenant)

      {:error, error} ->
        Logger.error(
          "Failed to load a staleness batch of #{length(ids)} stubs: #{inspect(error)}"
        )

        %{stubs_checked: 0, candidates_created: 0, hidden_by_dismissal: 0, errors: length(ids)}
    end
  end

  defp check_single_test(test_id, tenant_id, tenant) do
    # Load the specific test using Ash.get (more reliable than query filters)
    case Ash.get(Test, test_id, tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, test} ->
        # Check if test is a mock (staleness check only applies to mocks)
        if test.type == :mock do
          # Check this specific test for staleness
          result = check_test_for_staleness(test, tenant_id, tenant)

          case result do
            {:ok, %{created: created, hidden: hidden}} ->
              # `hidden_by_dismissal`: changes found but not offered, because
              # the operator already dismissed them (`DismissedChanges`).
              %{candidates_created: created, hidden_by_dismissal: hidden, test_found: true}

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

  # A failing listing query must not read as a quiet tenant. Swallowing it into
  # `[]` is what let this scan report clean runs for months while checking
  # nothing, so the failure is returned and the Oban job fails with it.
  defp check_tenant_mocks(tenant) do
    settings = effective_staleness_settings(tenant)

    with {:ok, mocks} <- check_tenant_mock_list(tenant, settings) do
      stubs = check_tenant_stub_list(tenant, settings)

      {:ok,
       %{
         mocks
         | candidates_created: mocks.candidates_created + stubs.candidates_created,
           hidden_by_dismissal: mocks.hidden_by_dismissal + stubs.hidden_by_dismissal,
           errors: mocks.errors + stubs.errors
       }
       |> Map.put(:stubs_checked, stubs.stubs_checked)}
    end
  end

  # Each kind the tenant switched off is said so in the log, once per scan,
  # rather than looking like a tenant with nothing due.
  defp check_tenant_mock_list(tenant, settings) do
    if kind_enabled?(tenant, :mocks) do
      with {:ok, test_ids} <- get_test_ids_to_check(tenant.id, settings),
           do: {:ok, check_listed_tests(test_ids, tenant)}
    else
      Logger.info("Mock staleness checks are off for tenant #{tenant.id}; no mock checked")
      {:ok, %{tests_checked: 0, candidates_created: 0, hidden_by_dismissal: 0, errors: 0}}
    end
  end

  defp check_tenant_stub_list(tenant, settings) do
    if kind_enabled?(tenant, :pipeline_tests) do
      check_tenant_stubs(tenant, settings)
    else
      Logger.info(
        "Pipeline test staleness checks are off for tenant #{tenant.id}; no stub checked"
      )

      %{stubs_checked: 0, candidates_created: 0, hidden_by_dismissal: 0, errors: 0}
    end
  end

  # The tenant's on/off switch for a kind of test (`mock_staleness_enabled`,
  # `pipeline_test_staleness_enabled`). A tenant that could not be loaded
  # has nothing switched off, as before the switches existed.
  defp kind_enabled?(%Tenant{mock_staleness_enabled: false}, :mocks), do: false

  defp kind_enabled?(%Tenant{pipeline_test_staleness_enabled: false}, :pipeline_tests),
    do: false

  defp kind_enabled?(_tenant, _kind), do: true

  defp check_listed_tests(test_ids, tenant) do
    Logger.info("Found #{length(test_ids)} tests to check for staleness")

    # No cap on the ID list: every due test is checked. Oban's uniqueness
    # covers the executing job, so a slow run delays the next tick rather than
    # overlapping it, and nothing is silently dropped.
    results =
      test_ids
      |> Enum.chunk_every(@batch_size)
      |> Enum.flat_map(fn batch_ids ->
        case load_test_batch(batch_ids, tenant.id) do
          {:ok, tests} ->
            Enum.map(tests, &check_test_for_staleness(&1, tenant.id, tenant))

          {:error, _reason} ->
            # Counted, not swallowed: these tests were due and were not checked.
            Enum.map(batch_ids, fn _id -> {:error, :batch_load_failed} end)
        end
      end)

    # `tests_checked` counts the tests a staleness comparison actually ran for.
    # A test whose batch failed to load, or whose own check timed out or
    # crashed, was NOT compared against anything — counting it here would read
    # as work done and hide the gap behind an `errors` figure nobody
    # cross-references. Both figures are reported, and both are logged.
    tests_checked = Enum.count(results, &match?({:ok, _}, &1))
    errors = Enum.count(results, &match?({:error, _}, &1))
    candidates_created = Enum.sum(for {:ok, %{created: count}} <- results, do: count)
    hidden_by_dismissal = Enum.sum(for {:ok, %{hidden: count}} <- results, do: count)

    %{
      tests_checked: tests_checked,
      candidates_created: candidates_created,
      hidden_by_dismissal: hidden_by_dismissal,
      errors: errors
    }
  end

  defp get_test_ids_to_check(tenant_id, settings) do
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
      |> Ash.Query.select([:id])

    case Ash.read(query, tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, tests} ->
        {:ok, Enum.map(tests, & &1.id)}

      {:error, error} ->
        Logger.error(
          "Failed to query tests for staleness check for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # Full rows, no `select`. A mock's request identity lives in `:conditions`,
  # not in a `:url`/`:method` attribute, and the readers reach for a dozen
  # further fields across `SimilarityMatcher`, `RequestIdentity`,
  # `ResponseDiffer` and `IgnoreRuleMatcher`; a hand-maintained field list here
  # drifted out of the resource once already and took the whole scan down with
  # it. The batch is what bounds the memory, so the list buys nothing.
  defp load_test_batch(ids, tenant_id) do
    # The ID list is a snapshot: a scan of a large tenant walks it over many
    # batches, and a mock can be disabled, retyped or deleted while it waits
    # its turn. Re-asserting the structural predicates here means the run
    # honours that decision instead of the state at listing time. The check
    # interval is deliberately NOT re-applied — this run is what is about to
    # stamp it.
    query =
      Test
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.filter(enabled == true)
      |> Ash.Query.filter(type == :mock)

    case Ash.read(query, tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, tests} ->
        {:ok, order_by_ids(tests, ids)}

      {:error, error} ->
        Logger.error(
          "Failed to load a staleness batch of #{length(ids)} tests: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # `id in ^ids` returns rows in whatever order the DB likes, which would drop
  # the oldest-first ordering the ID query established. Restoring it keeps a
  # run that cannot finish working through the tenant in a predictable order.
  # Rows that vanished between listing and loading simply fall out here.
  defp order_by_ids(tests, ids) do
    by_id = Map.new(tests, &{&1.id, &1})

    Enum.flat_map(ids, fn id ->
      case Map.get(by_id, id) do
        nil -> []
        test -> [test]
      end
    end)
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
    pending_count = count_pending_candidates(test, tenant_id)

    if pending_count >= settings.max_pending do
      Logger.debug(
        "Skipping staleness check for test #{test.id} - already has #{pending_count} pending candidates"
      )

      update_check_timestamp(test)
      CandidateSweeper.refresh_update_available(test, tenant_id)
      {:ok, %{created: 0, hidden: 0}}
    else
      do_process_test(test, tenant_id, tenant, pending_count, settings)
    end
  end

  defp do_process_test(test, tenant_id, tenant, pending_count, settings) do
    # A stub's watched headers, read once for every exchange it is compared
    # with (`StubDiff.prepare/1`).
    test = StubDiff.prepare(test)

    # Look for exchanges within the tenant's staleness window, and none
    # older than the exchange the saved answer came from: traffic from
    # before the answer was taken is not a newer version of it, and would
    # offer the change just taken back in reverse.
    newer_than =
      DateTime.utc_now()
      |> DateTime.add(-settings.window_hours, :hour)
      |> not_before_answer(test, tenant_id)

    # At most this many candidates may be created: the sample size, and never
    # past the pending cap.
    remaining_slots = settings.max_pending - pending_count
    create_limit = min(settings.sample_size, remaining_slots)

    rules = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)

    # Find similar exchanges (randomly sampled across the window by the matcher)
    # plus the status histogram behind them. Exchanges outside the test's own
    # status class are already gone: a 500 answering a request this mock
    # records as a 200 is an incident or a mismatched request, never a newer
    # version of the response.
    #
    # The sample is always the full `sample_size`, however few candidates may
    # still be created: it is also the live-vs-live volatility baseline, and a
    # mock near its pending cap would otherwise be judged on one or two
    # exchanges - too few to call a timestamp volatile, so every dismissed
    # change carrying one would come straight back.
    analysis =
      test
      |> SimilarityMatcher.analyze(
        tenant_id: tenant_id,
        threshold: settings.threshold,
        limit: settings.sample_size,
        newer_than: newer_than
      )
      |> upstream_answers(test)

    # Update last_staleness_check_at timestamp
    update_check_timestamp(test)

    # The mock's own response body is immutable for the whole run and may be
    # file-backed, so it is read and decoded exactly once here and handed to
    # everything that needs it.
    mock_body = mock_response_json(test)

    # What the operator already said no to, against this exact mock. A change
    # it covers is not offered again from the next exchange that carries it.
    digest = DismissedChanges.mock_digest(test)
    memory = %{digest: digest, dismissed: DismissedChanges.load(test, tenant_id, digest)}

    # The status question comes first and stands on its own. Until it is
    # answered, the exchanges carrying the other status contribute no body or
    # header candidates - see `ResponseComparability`.
    status_findings = record_status_finding(test, tenant_id, rules, analysis, settings, memory)

    # Endpoint drift is the second standing question: what does same-endpoint
    # traffic that is NOT this mock's request say about the response shape?
    drift_findings =
      record_body_drift_finding(test, tenant_id, rules, analysis, settings, mock_body, memory)

    similar_exchanges =
      Enum.filter(analysis.matches, fn %{exchange: exchange} ->
        Comparability.statuses_comparable?(test.status_code, exchange.status_code, rules)
      end)

    {findings, hidden_findings} =
      Enum.reduce([status_findings, drift_findings], {0, 0}, fn
        :hidden, {created, hidden} -> {created, hidden + 1}
        count, {created, hidden} -> {created + count, hidden}
      end)

    if similar_exchanges != [] do
      Logger.debug("Found #{length(similar_exchanges)} similar exchanges for test #{test.id}")

      # Every body this run compares, decoded once, plus the live-vs-live churn
      # baseline over the identity-matched samples: paths whose values disagree
      # among the samples themselves are noise, not staleness (contract §4).
      body = build_body_context(mock_body, similar_exchanges)

      # Candidates in sample order (newest first, then random), stopping once
      # `create_limit` have been created so the pending cap always holds.
      results =
        similar_exchanges
        |> Enum.reduce_while({0, []}, fn %{exchange: exchange, score: score} = match,
                                         {created, acc} ->
          if created >= create_limit do
            {:halt, {created, acc}}
          else
            result =
              create_update_candidate(
                test,
                exchange,
                score,
                Map.get(match, :explanation),
                body,
                memory,
                tenant_id,
                tenant,
                rules
              )

            created = if match?({:ok, _}, result), do: created + 1, else: created
            {:cont, {created, [result | acc]}}
          end
        end)
        |> elem(1)

      candidates_created = Enum.count(results, &match?({:ok, _}, &1)) + findings
      hidden = Enum.count(results, &match?({:skipped, :dismissed_before}, &1)) + hidden_findings

      CandidateSweeper.refresh_update_available(test, tenant_id)

      {:ok, %{created: candidates_created, hidden: hidden}}
    else
      CandidateSweeper.refresh_update_available(test, tenant_id)

      {:ok, %{created: findings, hidden: hidden_findings}}
    end
  end

  # The later of the window's start and when the exchange the saved answer
  # came from was recorded (`last_updated_from_exchange_id`, a mock's and a
  # stub view's). An answer from no exchange (written by hand), or one whose
  # exchange is no longer stored, has the window alone.
  defp not_before_answer(window_start, test, tenant_id) do
    with id when is_binary(id) <- Map.get(test, :last_updated_from_exchange_id),
         %DateTime{} = taken_at <- answer_recorded_at(tenant_id, id),
         :gt <- DateTime.compare(taken_at, window_start) do
      taken_at
    else
      _window -> window_start
    end
  end

  # By tenant and id, the table's key: the exchanges are partitioned by
  # tenant, and the id alone would be looked up in every partition.
  defp answer_recorded_at(tenant_id, exchange_id) do
    import Ecto.Query

    Alternera.Repo.one(
      from(e in Alternera.Proxy.HttpExchange,
        where: e.tenant_id == ^tenant_id and e.id == ^exchange_id,
        select: e.created_at
      )
    )
    |> case do
      %NaiveDateTime{} = at -> DateTime.from_naive!(at, "Etc/UTC")
      %DateTime{} = at -> at
      nil -> nil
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
  # one does not inflate the run's "candidates created", or `:hidden` when an
  # earlier dismissal covers it.
  defp record_status_finding(test, tenant_id, rules, analysis, settings, memory) do
    case drifted_statuses(test, rules, analysis) do
      [] ->
        0

      drifted ->
        store_status_finding(test, tenant_id, drifted, analysis, settings, memory)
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

  defp store_status_finding(test, tenant_id, drifted, analysis, settings, memory) do
    {dominant, _count} = hd(drifted)

    fingerprint =
      DismissedChanges.status_fingerprint(
        memory.digest,
        drifted,
        analysis.status_counts |> Map.values() |> Enum.sum()
      )

    summary =
      test
      |> status_finding_summary(analysis, settings)
      |> Map.put("fingerprint", fingerprint)

    case pending_finding(test, tenant_id, "status_only") do
      nil ->
        if DismissedChanges.covered?(fingerprint, memory.dismissed) do
          Logger.debug(
            "Skipping status finding for test #{test.id} - statuses " <>
              "#{inspect(fingerprint["statuses"])} at share #{fingerprint["share"]} " <>
              "were already dismissed"
          )

          :hidden
        else
          create_status_finding(test, tenant_id, dominant, analysis, summary)
        end

      existing ->
        refresh_finding(existing, tenant_id, summary)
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
          test_id: StalenessOwner.test_id(test),
          pipeline_test_stub_id: StalenessOwner.stub_id(test),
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

  # The evidence grows between runs, so the counts on an open finding are kept
  # current rather than frozen at first detection - "1 of 60" and "55 of 60" ask
  # for very different answers. Shared by the status and body-drift findings.
  defp carry_representative(summary, existing) do
    kept =
      (existing.diff_summary || %{})
      |> Map.take(@representative_keys)
      |> Map.filter(fn {_key, value} -> is_binary(value) end)

    Map.merge(summary, kept)
  end

  defp refresh_finding(candidate, tenant_id, summary) do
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
          Logger.error("Failed to refresh finding #{candidate.id}: #{inspect(error)}")

          :error
      end
    end
  end

  defp pending_finding(owner, tenant_id, comparison) do
    import Ecto.Query

    {field, owner_id} = owned_by(owner)

    Alternera.Repo.one(
      from(c in Alternera.Testing.TestUpdateCandidate,
        where:
          field(c, ^field) == ^owner_id and c.tenant_id == ^tenant_id and
            is_nil(c.applied_at) and is_nil(c.dismissed_at) and
            fragment("? ->> 'comparison' = ?", c.diff_summary, ^comparison),
        order_by: [desc: c.detected_at],
        limit: 1
      )
    )
  end

  # -- Body-drift finding (feature 032, contract §5) ---------------------------

  # One evidence-only finding per test: which JSON key-paths does
  # same-endpoint traffic (relevance-gate failures + sibling-id matches)
  # consistently carry — or consistently lack — compared to the mock's
  # recorded response? Values are never compared, only path presence.
  #
  # Returns the number of NEW findings (0 or 1); refreshing the pending one
  # does not count as created. `:hidden` when an earlier dismissal covers it.
  defp record_body_drift_finding(test, tenant_id, rules, analysis, settings, mock_body, memory) do
    drift_pool = drift_evidence(test, rules, Map.get(analysis, :drift_pool, []))

    cond do
      drift_pool == [] ->
        0

      mock_body == :not_json ->
        Logger.debug(
          "Skipping body drift for test #{test.id} - mock body kind is not JSON " <>
            "(#{inspect(test.response_content_type)})"
        )

        0

      true ->
        compute_and_store_drift_finding(
          test,
          tenant_id,
          rules,
          drift_pool,
          settings,
          mock_body,
          memory
        )
    end
  end

  # Only status-comparable, JSON-bodied evidence feeds the drift analysis
  # (contract §5.1). Status drift still goes through the Part 1 finding.
  #
  # `sourceable?/2` has to be re-applied here even though the matcher already
  # ran it: the `:template_only` half of the drift pool (sibling-id traffic)
  # never passed through that filter, and `statuses_comparable?/3` alone is not
  # a substitute because ignore rules can override it — a tenant with
  # `status_code.ignore_changes` would otherwise feed 5xx incident payloads
  # into the endpoint's shape analysis. The class gate is absolute (see
  # `ResponseComparability`).
  defp drift_evidence(test, rules, drift_pool) do
    Enum.filter(drift_pool, fn %{exchange: exchange} ->
      Comparability.completed?(exchange.termination) and
        Comparability.sourceable?(test.status_code, exchange.status_code) and
        Comparability.statuses_comparable?(test.status_code, exchange.status_code, rules) and
        json_content_type?(exchange.response_content_type)
    end)
  end

  defp compute_and_store_drift_finding(
         test,
         tenant_id,
         rules,
         drift_pool,
         settings,
         mock_body,
         memory
       ) do
    case mock_body do
      {:ok, mock_json} ->
        samples =
          drift_pool
          |> sample_drift_pool(test)
          |> Enum.flat_map(fn %{exchange: exchange} = entry ->
            case decoded_response_body(exchange) do
              nil -> []
              json -> [{exchange, json, entry}]
            end
          end)

        store_drift_finding(test, tenant_id, rules, mock_json, samples, settings, memory)

      {:error, reason} ->
        Logger.warning(
          "Cannot analyze body drift for test #{test.id}: mock body is not decodable JSON " <>
            "(#{inspect(reason)})"
        )

        0
    end
  end

  defp store_drift_finding(_test, _tenant_id, _rules, _mock_json, [], _settings, _memory), do: 0

  defp store_drift_finding(test, tenant_id, rules, mock_json, samples, settings, memory) do
    drifted = BodyPaths.drifted_paths(mock_json, sample_jsons(samples))

    added = reject_ignored_paths(drifted.added, rules)
    removed = reject_ignored_paths(drifted.removed, rules)

    if added == %{} and removed == %{} do
      Logger.debug(
        "No reportable body drift for test #{test.id} " <>
          "(#{map_size(drifted.added)} added / #{map_size(drifted.removed)} removed before ignore rules)"
      )

      0
    else
      fingerprint =
        DismissedChanges.drift_fingerprint(memory.digest, added, removed, drifted.observed)

      summary = %{
        "comparison" => "body_drift",
        "recorded_paths" => drifted.recorded_paths,
        "sampled" => length(samples),
        "window_hours" => settings.window_hours,
        "paths_added" => added,
        "paths_removed" => removed,
        "paths_observed" => Map.take(drifted.observed, Map.keys(added) ++ Map.keys(removed)),
        "map_guarded" => drifted.map_guarded,
        "fingerprint" => fingerprint
      }

      case pending_finding(test, tenant_id, "body_drift") do
        nil ->
          if DismissedChanges.covered?(fingerprint, memory.dismissed) do
            Logger.debug(
              "Skipping body drift finding for test #{test.id} - every drifted path " <>
                "was part of a dismissed finding"
            )

            :hidden
          else
            create_drift_finding(test, tenant_id, samples, added, summary)
          end

        existing ->
          # The pending finding keeps its own `exchange_id`, so its recorded
          # `representative_*` keys describe THAT exchange and must survive a
          # refresh — the recomputed summary has no reason of its own.
          refresh_finding(existing, tenant_id, carry_representative(summary, existing))
          0
      end
    end
  end

  defp sample_jsons(samples), do: Enum.map(samples, &elem(&1, 1))

  defp create_drift_finding(test, tenant_id, samples, added, summary) do
    {exchange, entry} = representative_drift_exchange(samples, added)

    # Why this sample was drift evidence rather than an update source, and why
    # it is this endpoint's traffic at all. The review modal shows them as the
    # drift finding's "paired on" line, next to the "update the mock from this
    # response" override, so the operator can see WHICH part of the request
    # identity did not match before repointing the mock at it. The endpoint
    # is the URL without its query, which may carry values.
    summary =
      Map.merge(summary, %{
        "representative_reason" => to_string(Map.get(entry, :reason) || "unknown"),
        "representative_via" => to_string(Map.get(entry, :via) || "unknown"),
        "representative_endpoint" => endpoint_of(exchange.url)
      })

    params = %{
      tenant_id: tenant_id,
      test_id: StalenessOwner.test_id(test),
      pipeline_test_stub_id: StalenessOwner.stub_id(test),
      exchange_id: exchange.id,
      similarity_score: 1.0,
      diff_summary: summary,
      response_diff: nil,
      headers_diff: %{},
      status_code_changed: false,
      detected_at: DateTime.utc_now()
    }

    case TestUpdateCandidate.create(params, tenant: tenant_id) do
      {:ok, _} ->
        Logger.info(
          "Recorded body drift finding for test #{test.id}: " <>
            "#{map_size(summary["paths_added"])} added / #{map_size(summary["paths_removed"])} removed " <>
            "path(s) across #{summary["sampled"]} sampled response(s)"
        )

        1

      {:error, error} ->
        Logger.error("Failed to record body drift finding for test #{test.id}: #{inspect(error)}")
        0
    end
  end

  # The newest sampled exchange exhibiting the top added path; the newest
  # sample when only removals are reported (data-model.md). Returns the
  # exchange with its drift-pool entry: the gate reason that made it drift
  # evidence and how it joined the endpoint's traffic (`:via`).
  defp representative_drift_exchange(samples, added) do
    by_newest =
      Enum.sort_by(
        samples,
        fn {exchange, _json, _entry} -> exchange.created_at end,
        {:desc, DateTime}
      )

    chosen =
      case top_added_path(added) do
        nil ->
          hd(by_newest)

        top_path ->
          Enum.find(by_newest, hd(by_newest), fn {_exchange, json, _entry} ->
            MapSet.member?(BodyPaths.extract_paths(json), top_path)
          end)
      end

    {exchange, _json, entry} = chosen
    {exchange, entry}
  end

  defp endpoint_of(url) when is_binary(url) do
    uri = URI.parse(url)

    port =
      if is_integer(uri.port) and uri.port != URI.default_port(uri.scheme || ""),
        do: ":#{uri.port}",
        else: ""

    "#{uri.scheme}://#{uri.host}#{port}#{uri.path}"
  end

  defp endpoint_of(_url), do: "unknown"

  defp top_added_path(added) when added == %{}, do: nil

  defp top_added_path(added) do
    {path, _count} = Enum.max_by(added, fn {_path, count} -> count end)
    path
  end

  defp reject_ignored_paths(paths, rules) do
    paths
    |> Enum.reject(fn {path, _count} -> IgnoreRuleMatcher.body_path_ignored?(path, rules) end)
    |> Map.new()
  end

  # Random across the window with the newest evidence always included —
  # the same shape as SimilarityMatcher's pool sampling.
  defp sample_drift_pool(entries, _test) when length(entries) <= @drift_body_sample_cap do
    entries
  end

  defp sample_drift_pool(entries, test) do
    Logger.info(
      "Body-sample cap for test #{test.id}: analyzing #{@drift_body_sample_cap} of " <>
        "#{length(entries)} drift-pool exchanges"
    )

    {newest, rest} =
      entries
      |> Enum.sort_by(fn %{exchange: exchange} -> exchange.created_at end, {:desc, DateTime})
      |> Enum.split(@drift_newest_bias_slots)

    newest ++ Enum.take_random(rest, @drift_body_sample_cap - @drift_newest_bias_slots)
  end

  defp decoded_response_body(exchange) do
    if json_content_type?(exchange.response_content_type) do
      case decode_body(ResponseDiffer.response_body(exchange)) do
        {:ok, json} ->
          json

        {:error, reason} ->
          Logger.warning(
            "Skipping undecodable response body of exchange #{exchange.id} for drift/volatility " <>
              "analysis: #{inspect(reason)}"
          )

          nil
      end
    else
      nil
    end
  end

  defp decode_body(nil), do: {:error, :missing_body}
  defp decode_body(body) when is_binary(body), do: Jason.decode(body)

  defp json_content_type?(content_type) when is_binary(content_type) do
    String.contains?(String.downcase(content_type), "json")
  end

  defp json_content_type?(_), do: false

  defp create_update_candidate(
         test,
         exchange,
         similarity_score,
         explanation,
         body,
         memory,
         tenant_id,
         tenant,
         rules
       ) do
    if candidate_exists?(test, exchange.id, tenant_id) do
      Logger.debug(
        "Skipping update candidate for test #{test.id}, exchange #{exchange.id} - candidate already exists"
      )

      {:skipped, :already_exists}
    else
      # A stub whose test compares its structure is diffed on its shape
      # (`StubDiff`), as the sweeper judges it.
      diff_result = StubDiff.generate(test, exchange, rules)

      evaluate_and_store_candidate(
        test,
        exchange,
        diff_result,
        similarity_score,
        explanation,
        body,
        memory,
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
         explanation,
         body,
         memory,
         tenant_id,
         tenant
       ) do
    differing = differing_body_paths(body.mock_json, Map.get(body.samples, exchange.id))

    # Enriched BEFORE the duplicate check: stored candidates carry the
    # enriched summary, so comparing the bare one would never match and the
    # dedup would silently stop working.
    # A structure-only diff holds no value: no value path is volatile in it.
    volatile = if StubDiff.structure?(diff_result), do: [], else: body.volatile

    diff_result =
      Map.put(
        diff_result,
        :diff_summary,
        enrich_summary(diff_result.diff_summary, explanation, differing, volatile)
      )

    fingerprint =
      DismissedChanges.exchange_fingerprint(
        memory.digest,
        differing,
        Map.get(body.samples, exchange.id),
        body.volatile,
        diff_result
      )

    diff_result = put_in(diff_result.diff_summary["fingerprint"], fingerprint)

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

      all_changes_volatile?(diff_result, differing, body.volatile) ->
        Logger.debug(
          "Skipping update candidate for test #{test.id}, exchange #{exchange.id} - " <>
            "every differing VALUE is live-vs-live volatile: #{inspect(differing.value)}"
        )

        {:skipped, :volatile_only}

      identical_diff_exists?(test, tenant_id, diff_result) ->
        Logger.debug(
          "Skipping update candidate for test #{test.id}, exchange #{exchange.id} - identical diff already pending"
        )

        {:skipped, :duplicate_diff}

      DismissedChanges.covered?(fingerprint, memory.dismissed) ->
        Logger.debug(
          "Skipping update candidate for test #{test.id}, exchange #{exchange.id} - " <>
            "every change was part of a dismissed candidate, with the same values"
        )

        {:skipped, :dismissed_before}

      true ->
        TestUpdateCandidate.create(
          %{
            tenant_id: tenant_id,
            test_id: StalenessOwner.test_id(test),
            pipeline_test_stub_id: StalenessOwner.stub_id(test),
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

  # Whether the whole diff is explained by live-vs-live churn: every differing
  # VALUE is volatile, and there is nothing else (a changed set of key-paths,
  # headers, status) to decide on.
  #
  # Only value differences can be churn. A key-path the upstream has started —
  # or stopped — sending is real drift even when its value churns from request
  # to request, and suppressing it would hide the change completely: the
  # body-drift finding cannot pick it up either, because that reads only the
  # drift pool, never the identity matches. So a non-empty `:presence` set
  # always survives to become a candidate.
  #
  # `differing == nil` means the bodies could not be compared as JSON — never
  # suppress in that case (contract §4.4: absence of judgment is not a
  # judgment).
  #
  # A structure-only diff (`StubDiff`) is never churn: it holds only paths,
  # headers and a status class that changed, none of them a value.
  defp all_changes_volatile?(diff_result, differing, volatile) do
    not StubDiff.structure?(diff_result) and is_map(differing) and differing.presence == [] and
      differing.value != [] and
      volatile != [] and
      Enum.all?(differing.value, &(&1 in volatile)) and
      diff_result.headers_diff in [nil, %{}] and
      diff_result.status_code_changed != true
  end

  # The pairing explanation and the volatile subset ride the summary map so
  # the review modal can render them (data-model.md). String keys only — the
  # payload round-trips through JSONB.
  defp enrich_summary(diff_summary, explanation, differing, volatile) do
    # Only VALUE differences are churn candidates — a path that is simply
    # present on one side and absent on the other is not a value the chips
    # should offer to ignore.
    volatile_subset =
      case differing do
        %{value: paths} -> Enum.filter(paths, &(&1 in volatile))
        nil -> []
      end

    diff_summary
    |> then(fn summary ->
      if is_map(explanation), do: Map.put(summary, "match", explanation), else: summary
    end)
    |> then(fn summary ->
      if volatile_subset != [],
        do: Map.put(summary, "volatile_paths", volatile_subset),
        else: summary
    end)
  end

  # The mock's own response body, read and decoded ONCE per run. It is
  # immutable for the whole run and may be file-backed, so re-reading it per
  # candidate (as this used to) meant one storage read per matched exchange.
  #
  # Three states, all of which a caller has to tell apart: `:not_json` (nothing
  # to analyze, and the drift finding says so at debug), `{:error, reason}`
  # (JSON that would not decode — worth a warning) and `{:ok, json}`.
  defp mock_response_json(test) do
    if json_content_type?(test.response_content_type) do
      decode_body(ResponseDiffer.response_body(test))
    else
      :not_json
    end
  end

  # Every decoded body this run's candidate evaluation needs, plus the
  # live-vs-live volatility baseline over the identity-matched samples: value
  # paths that disagree among the samples themselves. Each exchange body is
  # read and decoded once here rather than once for the baseline and again per
  # candidate. Non-JSON or undecodable bodies contribute nothing (and are
  # logged by the decode helper).
  defp build_body_context(:not_json, _similar_exchanges),
    do: %{mock_json: nil, samples: %{}, volatile: []}

  defp build_body_context(mock_body, similar_exchanges) do
    samples =
      similar_exchanges
      |> Enum.flat_map(fn %{exchange: exchange} ->
        case decoded_response_body(exchange) do
          nil -> []
          json -> [{exchange.id, json}]
        end
      end)
      |> Map.new()

    %{
      mock_json: if(match?({:ok, _}, mock_body), do: elem(mock_body, 1)),
      samples: samples,
      volatile: samples |> Map.values() |> BodyPaths.volatile_paths()
    }
  end

  # The body paths on which this candidate's diff turns, split by kind:
  #
  #   * `:presence` — key-paths one side carries and the other does not;
  #   * `:value`    — key-paths both sides carry with different values.
  #
  # The split is load-bearing for `all_changes_volatile?/3`: only value
  # differences can be dismissed as live-vs-live churn.
  #
  # `nil` when either side is not decodable JSON.
  defp differing_body_paths(nil, _exchange_json), do: nil
  defp differing_body_paths(_mock_json, nil), do: nil

  defp differing_body_paths(mock_json, exchange_json) do
    test_paths = BodyPaths.extract_paths(mock_json)
    exchange_paths = BodyPaths.extract_paths(exchange_json)

    presence =
      MapSet.union(
        MapSet.difference(test_paths, exchange_paths),
        MapSet.difference(exchange_paths, test_paths)
      )

    %{
      presence: presence |> MapSet.to_list() |> Enum.sort(),
      # `volatile_paths/1` only judges paths present in BOTH documents, which
      # is exactly the value-difference set.
      value: BodyPaths.volatile_paths([mock_json, exchange_json])
    }
  end

  # Check if a candidate already exists for this test+exchange pair
  # (either pending, applied, or dismissed - we don't want to suggest the same exchange twice)
  defp candidate_exists?(owner, exchange_id, tenant_id) do
    import Ecto.Query

    {field, owner_id} = owned_by(owner)

    Alternera.Repo.exists?(
      from(c in Alternera.Testing.TestUpdateCandidate,
        where:
          field(c, ^field) == ^owner_id and
            c.exchange_id == ^exchange_id and
            c.tenant_id == ^tenant_id
      )
    )
  end

  # Check if a pending candidate with an identical diff_summary already exists for this test.
  # This prevents duplicate "Changes: Body" entries when multiple exchanges produce the same diff.
  # We compare diff_summary (a stable JSON map) rather than response_diff (text that may be
  # normalized differently when stored in the database).
  defp identical_diff_exists?(owner, tenant_id, diff_result) do
    import Ecto.Query

    {field, owner_id} = owned_by(owner)

    diff_summary = diff_result.diff_summary
    status_changed = diff_result.status_code_changed == true

    return_early =
      diff_summary == nil or diff_summary == %{}

    if return_early do
      false
    else
      # The pairing explanation is EXCHANGE-specific — it carries that
      # exchange's similarity dimensions — so leaving it in the comparison
      # makes every summary unique and the dedup below never fires: two
      # exchanges with byte-identical diffs but, say, a different set of
      # request headers score differently and both become candidates. Worse,
      # the deliberately CONSTANT `body_not_compared` summary (see
      # `ResponseDiffer.generate_diff/3`) stops collapsing at all. Strip
      # `match` from both sides; the stored row keeps it for the review modal.
      # The dismissal `fingerprint` goes too: it is bookkeeping, and keeping it
      # would change what counts as a duplicate here.
      comparable = Map.drop(diff_summary, ["match", "fingerprint"])

      # Use JSONB comparison in Postgres for exact match on diff_summary
      Alternera.Repo.exists?(
        from(c in Alternera.Testing.TestUpdateCandidate,
          where:
            field(c, ^field) == ^owner_id and
              c.tenant_id == ^tenant_id and
              is_nil(c.applied_at) and
              is_nil(c.dismissed_at) and
              c.status_code_changed == ^status_changed and
              fragment(
                "(?::jsonb - 'match' - 'fingerprint') = ?::jsonb",
                c.diff_summary,
                ^comparable
              )
        )
      )
    end
  end

  defp count_pending_candidates(owner, tenant_id) do
    import Ecto.Query

    {field, owner_id} = owned_by(owner)

    Alternera.Repo.aggregate(
      from(c in Alternera.Testing.TestUpdateCandidate,
        where:
          field(c, ^field) == ^owner_id and
            c.tenant_id == ^tenant_id and
            is_nil(c.applied_at) and
            is_nil(c.dismissed_at)
      ),
      :count
    )
  end

  # A stub holds the upstream's answer before any response step (FR-043),
  # so the exchanges it is compared with show theirs: the headers the
  # upstream sent (`OriginalResponse`), not the ones the client got. The
  # response body columns are the upstream's already.
  defp upstream_answers(analysis, %StubView{}) do
    as_sent = fn exchange ->
      Map.put(
        exchange,
        :response_headers,
        TestFromExchange.pre_pipeline_response_headers(exchange)
      )
    end

    %{
      analysis
      | matches: Enum.map(analysis.matches, &Map.update!(&1, :exchange, as_sent)),
        status_examples:
          Map.new(analysis.status_examples, fn {status, ex} -> {status, as_sent.(ex)} end)
    }
  end

  defp upstream_answers(analysis, _mock), do: analysis

  # The candidate column naming `owner` (a mock, or a pipeline test's stub)
  # and its id.
  defp owned_by(owner), do: {StalenessOwner.field(owner), owner.id}

  defp update_check_timestamp(test) do
    case StalenessOwner.record_state(
           test,
           %{last_staleness_check_at: DateTime.utc_now()},
           test.tenant_id
         ) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("Failed to update check timestamp for test #{test.id}: #{inspect(error)}")
        {:error, error}
    end
  end
end
