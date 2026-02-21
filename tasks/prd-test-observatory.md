# PRD: Test Observatory

## Introduction

A continuous test monitoring and benchmarking system for ReactiveProxy. It runs system tests and load tests on a configurable schedule, stores structured results and raw output in PostgreSQL, and presents historical trends through a LiveView dashboard. The goal is to catch regressions early (both correctness and performance) and track performance trends over time for capacity planning.

The system runs entirely within the ReactiveProxy application using **Oban** for job scheduling and execution. Test execution is orchestrated as a chain of Oban workers: pull → restart → test. This leverages Oban's built-in retry logic, job persistence across restarts, concurrency control, and observability via Oban Web.

### Architecture: Chained Oban Workers

The proxy restart problem (the Oban worker would kill itself) is solved by splitting execution into chained jobs:

```
Oban Cron / Manual Trigger
  → PullWorker: git fetch, compare local vs remote HEAD
    → if already up-to-date: skip pull/restart, enqueue TestWorker directly
    → if new commits: git pull, mix deps.get, mix compile
      → on success: enqueue RestartWorker (scheduled_at: +10s)
  → RestartWorker:
      → enqueue TestWorker (scheduled_at: +60s)  ← saved in Postgres BEFORE restart
      → systemctl restart reactive_proxy          ← BEAM dies here
      → proxy boots, Oban starts, TestWorker fires at scheduled time
  → TestWorker: poll health endpoint, run tests, parse output, store results
```

Each step is independently retryable. The TestWorker job survives the proxy restart because it's persisted in Postgres before the restart command is issued.

## Goals

- Automatically run system tests (~hourly) and load tests (~nightly) against the proxy
- Pull latest code and restart the proxy before each test run
- Store structured results (pass/fail, metrics, timings) and raw output in PostgreSQL
- Present test history, drill-down views, and trend charts in a LiveView dashboard
- Track performance metrics (latency percentiles, throughput, error rates) over time
- Identify which git commits introduced regressions
- Notify via the existing notification system when git pull/compile fails (with retry)

## User Stories

### US-001: Ash resources for test runs and results
**Description:** As a developer, I need Ash resources to store test run metadata, individual test results, and performance metrics so that all test data is persisted and queryable.

**Acceptance Criteria:**
- [ ] `ObservatoryTestRun` Ash resource backed by `observatory_test_runs` table with: id (UUID), type (system/load), git_sha, git_branch, git_commit_message, started_at, finished_at, status (pending/running/passed/failed/error), trigger (scheduled/manual), protocol (for load tests), raw_output (text, full stdout/stderr)
- [ ] `ObservatoryTestResult` Ash resource backed by `observatory_test_results` table with: id, run_id (belongs_to), test_file, test_name, status (pass/fail/skip/error), duration_ms, error_message, stacktrace
- [ ] `ObservatoryPerformanceMetric` Ash resource backed by `observatory_performance_metrics` table with: id, run_id (belongs_to), scenario_name, scenario_number, metric_name, value (float), unit (string)
- [ ] Proper indexes on run_id, type, status, started_at, git_sha
- [ ] Migration generated via `mix ash.codegen`
- [ ] Ash relationships: run has_many results, run has_many metrics

### US-002: Oban worker - git pull and compile
**Description:** As an operator, I want an Oban worker to pull latest code and compile before running tests so that tests always run against the newest version.

**Acceptance Criteria:**
- [ ] `Observatory.PullWorker` Oban worker that first checks if local HEAD matches remote HEAD (`git fetch` then compare `HEAD` vs `origin/<branch>`)
- [ ] If already on latest SHA: skips pull/compile/restart, creates `ObservatoryTestRun` record and enqueues `TestWorker` directly (no restart needed). This prevents unnecessary restarts when multiple cron schedules overlap
- [ ] If new commits exist: executes `git pull` then `mix deps.get && mix compile`
- [ ] On pull/compile failure: Oban retries up to 3 times with backoff
- [ ] On final failure (max attempts exhausted): creates a notification via the existing Notification Ash resource (category: `:system`, severity: `:error`) and does NOT enqueue downstream workers
- [ ] On success with new code: captures git SHA, branch, and commit message (first line), creates an `ObservatoryTestRun` record with status `pending`, and enqueues `RestartWorker` scheduled 10 seconds in the future
- [ ] The test run ID is passed to downstream workers via job args

### US-003: Oban worker - proxy restart and health check
**Description:** As an operator, I want an Oban worker to restart the proxy after code updates and verify it's healthy before running tests.

**Acceptance Criteria:**
- [ ] `Observatory.RestartWorker` Oban worker that restarts the proxy via a configurable command (default: `systemctl restart reactive_proxy`)
- [ ] After restart, polls the health endpoint (`GET /api/system/health`) until it returns 200
- [ ] Health check has a configurable timeout (default: 60 seconds) with 2-second poll interval
- [ ] On health check timeout: creates a notification and marks the test run as `error`
- [ ] On success: enqueues `TestWorker` with the test run ID, scheduled 60 seconds in the future
- [ ] Enqueues TestWorker *before* issuing the restart command (job is safe in Postgres)
- [ ] Then issues the restart command (BEAM dies, but TestWorker persists)
- [ ] Restart command is configurable via application config

### US-004: Oban worker - system test execution
**Description:** As an operator, I want an Oban worker to execute system tests and parse the results into structured data.

**Acceptance Criteria:**
- [ ] `Observatory.TestWorker` Oban worker (handles both system and load test types based on job args)
- [ ] On startup: polls health endpoint until 200 before running any tests (handles variable boot times after restart)
- [ ] For system tests: executes `./system_test/run_system_test.sh` and captures full stdout/stderr
- [ ] Parses ExUnit output to extract: total tests, passed, failed, skipped counts
- [ ] Parses per-file results (PASSED / FAILED lines)
- [ ] Parses individual test names and durations where available from ExUnit output
- [ ] Stores raw output in `ObservatoryTestRun.raw_output`
- [ ] Stores parsed results as `ObservatoryTestResult` records (one row per test/file)
- [ ] Updates run status to `passed` if 0 failures, `failed` otherwise
- [ ] Updates run `finished_at` timestamp

### US-005: Oban worker - load test execution
**Description:** As an operator, I want the test worker to execute load tests with warmup and capture all performance metrics.

**Acceptance Criteria:**
- [ ] `Observatory.TestWorker` handles load test type based on job args
- [ ] Executes load tests sequentially for each protocol (http → https → http2) within a single worker execution to avoid resource contention and ensure clean metrics per protocol
- [ ] Runs warmup first (`-w 1` flag) before actual test
- [ ] Runs all 5 scenarios (light through overload) per protocol
- [ ] Captures metrics via the `/api/test/metrics/report` endpoint after each protocol run
- [ ] Stores metrics as `ObservatoryPerformanceMetric` records: p50_latency, p95_latency, p99_latency, max_latency, throughput_rps, error_rate, overhead_total, overhead_auth, overhead_routing, overhead_connect, db_queue_avg, db_queue_p95
- [ ] Stores per-scenario metrics (each scenario is a separate set of rows)
- [ ] Captures raw stdout/stderr in `ObservatoryTestRun.raw_output`
- [ ] One `ObservatoryTestRun` record per protocol (type: `load`, protocol: `http`/`https`/`http2`)

### US-006: Oban cron scheduling
**Description:** As an operator, I want tests to run on a configurable schedule so I don't have to trigger them manually.

**Acceptance Criteria:**
- [ ] Oban cron plugin configured for system test schedule (default: every 60 minutes)
- [ ] Oban cron plugin configured for load test schedule (default: `0 2 * * *` - 2 AM nightly)
- [ ] Cron schedules configurable via application config
- [ ] Oban's built-in unique job options prevent concurrent runs of the same type
- [ ] Cron triggers `PullWorker` which kicks off the full chain
- [ ] Observable via Oban Web dashboard (already installed as dev dependency)
- [ ] Scheduler can be paused/resumed via Oban's `pause_queue` / `resume_queue`

### US-007: Dashboard - latest run status
**Description:** As a developer, I want to see the latest test run status at a glance so I know if the proxy is healthy.

**Acceptance Criteria:**
- [ ] New route: `/observatory` showing a dashboard LiveView
- [ ] Shows latest system test run: status badge (green/red/yellow), time ago, pass rate, git SHA
- [ ] Shows latest load test runs (one per protocol): status badge, time ago, git SHA
- [ ] Quick stats: total runs today, current pass rate, runs in last 24h
- [ ] Auto-updates via PubSub when new runs complete
- [ ] Link to navigation from the main app sidebar/header

### US-008: Dashboard - test run history
**Description:** As a developer, I want to browse historical test runs and filter them so I can find specific runs.

**Acceptance Criteria:**
- [ ] List view of all test runs, newest first, with pagination
- [ ] Columns: type, status, git SHA (truncated), branch, trigger, started_at, duration, pass rate
- [ ] Filters: type (system/load/all), status (passed/failed/error/all), branch (dropdown), date range
- [ ] Clickable rows to drill down into individual run details

### US-009: Dashboard - test run detail view
**Description:** As a developer, I want to drill into a specific test run to see all individual results and identify failures.

**Acceptance Criteria:**
- [ ] Route: `/observatory/runs/:id`
- [ ] Header: run type, status, git info, duration, trigger
- [ ] For system tests: table of all test results with file, name, status, duration
- [ ] Failed tests highlighted and shown first
- [ ] Expandable error messages and stacktraces for failed tests
- [ ] For load tests: table of performance metrics grouped by scenario
- [ ] Collapsible raw output section for debugging
- [ ] Navigation: previous/next run links

### US-010: Dashboard - performance trend charts
**Description:** As a developer, I want to see performance trends over time so I can identify regressions and improvements.

**Acceptance Criteria:**
- [ ] Route: `/observatory/trends`
- [ ] System test trend: pass rate (%) over time as a line chart
- [ ] Load test trends (one chart per metric category):
  - Latency chart: p50, p95, p99 lines over time
  - Throughput chart: requests/sec over time
  - Error rate chart: % over time
- [ ] Selectable time range: 24h, 7d, 30d, 90d, all
- [ ] Selectable protocol filter for load test trends
- [ ] Selectable scenario filter for load test trends
- [ ] Git SHA labels on x-axis (or on hover) to correlate with commits
- [ ] Visual indicators when a metric changes significantly between runs (regression/improvement markers)
- [ ] Charts rendered with ApexCharts via LiveView hooks (reuse existing `timeline_chart.js` patterns)

### US-011: Dashboard - run comparison
**Description:** As a developer, I want to compare two test runs side-by-side to see what changed.

**Acceptance Criteria:**
- [ ] Selectable from run history: checkbox to select two runs, then "Compare" button
- [ ] Side-by-side view showing:
  - For system tests: which tests changed status (newly failing, newly passing)
  - For load tests: metric deltas with color coding (green = improved, red = regressed)
- [ ] Percentage change displayed for each metric
- [ ] Git diff link between the two SHAs (link to git log or GitHub compare)

### US-012: Manual trigger from UI
**Description:** As a developer, I want to trigger a test run from the web UI without SSH access.

**Acceptance Criteria:**
- [ ] "Run Now" buttons on dashboard for system tests and load tests
- [ ] Button disabled while a run is in progress (shows "Running..." with spinner)
- [ ] Clicking inserts a new `PullWorker` Oban job, which kicks off the full chain
- [ ] New run appears in history immediately with `pending` status
- [ ] Live status updates as the run progresses (pending → running → passed/failed)
- [ ] Oban unique options prevent duplicate manual triggers while a run is active

## Functional Requirements

- FR-1: Test execution is orchestrated as chained Oban workers: PullWorker → RestartWorker → TestWorker
- FR-2: PullWorker executes `git pull` and `mix compile` with up to 3 Oban retries on failure
- FR-3: RestartWorker restarts the proxy via a configurable shell command and polls the health endpoint
- FR-4: TestWorker parses system test output to extract per-test results (name, status, duration)
- FR-5: TestWorker captures load test metrics via the existing `/api/test/metrics/report` API
- FR-6: All load test runs must include warmup (`-w 1`) and run all 5 scenarios for all protocols (http, https, http2)
- FR-7: Both structured results and raw stdout/stderr must be stored per run
- FR-8: Oban unique job options prevent concurrent runs of the same type
- FR-9: The dashboard must auto-update when new run data is available (via PubSub)
- FR-10: Trend charts must support time range and protocol/scenario filtering
- FR-11: The comparison view must show metric deltas with percentage changes
- FR-12: Failed git pull/compile must create a notification via the existing Notification Ash resource
- FR-13: Each run must store git SHA, branch, and commit message
- FR-14: The dashboard must be accessible at `/observatory` without authentication (same as existing monitor)
- FR-15: Test data is retained indefinitely (no automatic cleanup)
- FR-16: The entire Observatory feature must be behind a feature flag (`observatory_enabled`), defaulting to `true` in dev and `false` in prod. When disabled: Oban cron jobs are not registered, routes return 404, navigation link is hidden

## Non-Goals

- Email/Slack/external alerting (future phase - internal notifications only for now)
- Testing remote/staging servers from the runner (test scripts already support this, but runner only targets local)
- Automatic rollback on regression detection
- Multi-server orchestration or distributed test execution
- Modifying the existing system test or load test scripts (parse their output as-is)
- Real-time streaming of test output to the UI (raw output viewable after completion)
- Data retention/cleanup policies (keep everything)

## Design Considerations

- Reuse existing UI patterns from the monitor pages (tables, filters, status badges)
- Use the existing `core_components.ex` for form inputs, tables, and badges
- Charts via **ApexCharts** (already installed), integrated through LiveView hooks following existing `timeline_chart.js` patterns
- Navigation: add "Observatory" link to the main sidebar alongside Monitor, Rules, Tests
- Color scheme: green = passed/improved, red = failed/regressed, yellow = running/warning, gray = skipped

## Technical Considerations

- **Oban for orchestration**: Leverages existing Oban installation. Chained workers solve the restart problem - jobs persist in Postgres and survive BEAM restarts. Oban Web (already installed as dev dep) provides job observability for free
- **Chained worker pattern**: Each worker enqueues the next on success. On failure, the chain stops and a notification is created. The test run record ID is passed through job args to maintain context across the chain
- **Restart survival**: RestartWorker enqueues TestWorker *before* issuing the restart command, with a scheduled delay (e.g., `scheduled_at: 60s from now`). Then it issues `systemctl restart`. The BEAM dies, but the TestWorker job is safely in Postgres. When the proxy boots back up, Oban starts, the scheduled time arrives, and TestWorker runs. TestWorker polls the health endpoint before starting tests to handle cases where boot takes longer than expected
- **Oban queues**: Use a dedicated `:observatory` queue with concurrency of 1 to prevent parallel test runs
- **Ash resources**: All observatory data modeled as Ash resources for consistency with the rest of the codebase
- **Output parsing**: System test output follows a known format (ExUnit + shell script summary). Load test metrics come from the existing JSON API. Parsing should be robust to minor format changes
- **Storage**: Raw output stored as `text` column. No cleanup - data retained indefinitely. Monitor DB size over time
- **Existing metrics infrastructure**: The `PerformanceMetrics` GenServer and `/api/test/metrics/report` endpoint already provide structured JSON. The TestWorker should use this rather than parsing stdout
- **Health check API key**: The workers need a valid API key for health check and metrics endpoints. Store in application config
- **PubSub for UI updates**: Workers broadcast on `"observatory:runs"` topic when run status changes, so the LiveView dashboard can update in real-time

## Success Metrics

- Test runs execute reliably on schedule without manual intervention
- System test results are available in the UI within 5 minutes of completion
- Load test trends clearly show performance changes correlated with git commits
- Regressions are visually identifiable within one dashboard visit
- Raw output is always available for debugging failed runs

## Resolved Design Decisions

1. **RestartWorker enqueue order**: RestartWorker enqueues TestWorker *before* issuing the restart command, with `scheduled_at: 60s` delay. The job is safe in Postgres. TestWorker polls health endpoint on startup to handle variable boot times.
2. **Load test protocol execution**: Sequential within one TestWorker (http → https → http2). Avoids resource contention that would skew metrics.
3. **Overlapping cron schedules**: PullWorker checks `git fetch` + compare local vs remote HEAD. If already on latest SHA, skips pull/compile/restart and enqueues TestWorker directly. This prevents the 2:05 AM system test cron from restarting the proxy while a 2:00 AM load test is running.

## Open Questions

None - ready for implementation.
