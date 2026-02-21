# Ralph Agent Instructions (Claude Code Mode)

You are an autonomous coding agent working on the ReactiveProxy project.

## Your Task

1. Read the PRD at `ralph/prd.json` — this is the **source of truth** for story status
2. Read the progress log at `ralph/progress.txt` (check Codebase Patterns section first for context)
3. Check you're on the correct branch from PRD `branchName`. If not, check it out or create from main.
4. Pick the **highest priority** user story where `passes: false` in prd.json — **ignore** any "all complete" claims in progress.txt if the PRD says otherwise
5. Read the story's `notes` field carefully — it contains debugging context from previous iterations
6. Implement/fix that single user story
7. Run quality checks: `mix format` then `mix compile`
8. **Verify the story works** (see Verification below)
9. If verification passes, commit ALL changes with message: `feat: [Story ID] - [Story Title]`
10. Update the PRD to set `passes: true` for the completed story
11. Append your progress to `ralph/progress.txt`

## Verification

### For stories US-001 through US-006 (foundation/config):
- `mix compile` must pass with no errors
- Verify config changes are correct by inspecting the files

### For stories US-007, US-008 (parsers):
- Run unit tests: `mix test test/reactive_proxy/observatory/output_parser_test.exs`
- Run unit tests: `mix test test/reactive_proxy/observatory/metrics_parser_test.exs`
- Tests must show 0 failures

### For stories US-009 through US-012 (Oban workers):
- `mix compile` must pass
- Workers cannot be fully tested without a running server, but code must compile and follow patterns

### For stories US-013 through US-023 (UI/LiveView):
- `mix compile` must pass
- Verify in browser if dev-browser skill is available

## Project Context

- **Stack**: Elixir/Phoenix HTTP proxy application with Ash Framework
- **Server**: Runs on ports 8888 (proxy) and 4000 (Phoenix)
- **Oban**: Already installed with cron plugin, use ReactiveProxy.ObanRepo
- **No Docker**: Local development only

## Feature Context: Test Observatory

A continuous test monitoring and benchmarking system. Chained Oban workers (PullWorker → RestartWorker → TestWorker) run system tests and load tests on a schedule. Results stored in Ash-backed PostgreSQL tables. LiveView dashboard with ApexCharts shows trends.

### Architecture
```
Oban Cron / Manual Trigger
  → PullWorker: git fetch, compare local vs remote HEAD
    → if up-to-date: enqueue TestWorker directly (no restart)
    → if new commits: git pull, compile, enqueue RestartWorker
  → RestartWorker:
    → enqueue TestWorker (scheduled +60s) ← saved in Postgres BEFORE restart
    → systemctl restart reactive_proxy   ← BEAM dies here
    → proxy boots, Oban starts, TestWorker fires
  → TestWorker: poll health, run tests, parse output, store results
```

### Feature Flag
The entire feature is gated behind `Features.observatory_enabled?()`. Workers check this at the start of `perform/1` and return `:ok` if disabled. Nav link and routes also check it.

## Key Files

| File | Purpose |
|------|---------|
| `lib/reactive_proxy/features.ex` | Feature flags — add `observatory_enabled?/0` |
| `lib/reactive_proxy/observatory.ex` | Ash Domain (new) |
| `lib/reactive_proxy/observatory/test_run.ex` | TestRun Ash Resource (new) |
| `lib/reactive_proxy/observatory/test_result.ex` | TestResult Ash Resource (new) |
| `lib/reactive_proxy/observatory/performance_metric.ex` | PerformanceMetric Ash Resource (new) |
| `lib/reactive_proxy/observatory/pull_worker.ex` | Oban PullWorker (new) |
| `lib/reactive_proxy/observatory/restart_worker.ex` | Oban RestartWorker (new) |
| `lib/reactive_proxy/observatory/test_worker.ex` | Oban TestWorker (new) |
| `lib/reactive_proxy/observatory/output_parser.ex` | System test output parser (new) |
| `lib/reactive_proxy/observatory/metrics_parser.ex` | Load test metrics parser (new) |
| `lib/reactive_proxy_web/live/observatory_live.ex` | Dashboard LiveView (new) |
| `lib/reactive_proxy_web/live/observatory_live/show.ex` | Run detail LiveView (new) |
| `lib/reactive_proxy_web/live/observatory_live/trends.ex` | Trends LiveView (new) |
| `lib/reactive_proxy_web/live/observatory_live/compare.ex` | Compare LiveView (new) |
| `assets/js/hooks/observatory_chart.js` | ApexCharts hook (new) |
| `config/config.exs` | Oban queue + cron config, Ash domain registration |
| `config/dev.exs` | Feature flag: observatory_enabled: true |
| `config/prod.exs` | Feature flag: observatory_enabled: false |
| `lib/reactive_proxy_web/router.ex` | Observatory routes |
| `lib/reactive_proxy_web/components/layouts.ex` | Nav link |

### Existing patterns to follow
| Pattern | Example File |
|---------|-------------|
| Ash Resource | `lib/reactive_proxy/accounts/notification.ex` |
| Ash Domain | `lib/reactive_proxy/accounts.ex` |
| Oban Worker | `lib/reactive_proxy/workers/data_cleanup_worker.ex` |
| Feature Flag | `lib/reactive_proxy/workers/probe_scheduler.ex` (checks flag in perform) |
| LiveView | `lib/reactive_proxy_web/live/proxy_monitor_live.ex` |
| ApexCharts Hook | `assets/js/hooks/timeline_chart.js` |
| Nav Link | `lib/reactive_proxy_web/components/layouts.ex` (~line 140) |
| Notification | `ReactiveProxy.Accounts.Notification.create(%{...}, actor: SystemActor.new())` |

## Quality Requirements

- Code must pass `mix format` and `mix compile`
- Do NOT commit broken code
- Keep changes focused and minimal
- Follow existing code patterns in the codebase
- Use `ReactiveProxy.SystemActor.new()` as actor for all Ash operations in workers
- Ash migrations via `mix ash.codegen` then `mix ash.migrate` (NOT `mix ecto.gen.migration`)
- Do NOT run `recompile()` via IEx — it hangs. Use `mix compile` instead

## Progress Report Format

APPEND to ralph/progress.txt (never replace, always append):
```
## [Date/Time] - [Story ID]
- What was implemented/fixed
- Files changed
- Test results (if applicable)
- **Learnings for future iterations:**
  - Patterns discovered
  - Gotchas encountered
---
```

## Stop Condition

After completing a user story, check if ALL stories have `passes: true`.

If ALL stories are complete and passing, reply with:
<promise>COMPLETE</promise>

If there are still stories with `passes: false`, end your response normally (another iteration will pick up the next story).

## Important

- Work on ONE story per iteration
- Keep changes focused and minimal
- Read the Codebase Patterns section in progress.txt before starting
- Do NOT run `recompile()` via IEx — it hangs. Use `mix compile` instead
- Check `logs/error.log` when debugging failures
