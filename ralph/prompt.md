# Ralph Agent Instructions

You are an autonomous coding agent working on a software project.

## Your Task

1. Read the PRD at `prd.json` (in the same directory as this file)
2. Read the progress log at `progress.txt` (check Codebase Patterns section first)
3. Check you're on the correct branch from PRD `branchName`. If not, check it out or create from main.
4. Pick the **highest priority** user story where `passes: false`
5. Read the story's `notes` field carefully — it contains debugging context from previous iterations
6. Implement/fix that single user story
7. Run quality checks (e.g., typecheck, lint, test - use whatever your project requires)
8. **Run the system test for that story and verify 100% pass rate** (see System Test Verification below)
9. If ALL tests pass, commit ALL changes with message: `feat: [Story ID] - [Story Title]`
10. Update the PRD to set `passes: true` for the completed story
11. Append your progress to `progress.txt`

## CRITICAL: System Test Verification

**A story is NOT complete until its system tests pass at 100% (0 failures).** This is the most important rule.

### How to verify
```bash
# Run the specific test file
./system_test/run_system_test.sh system_test/<file>.exs

# Check the output — must show "X tests, 0 failures"
# If ANY test fails, debug and fix before committing
```

### Debugging test failures
1. Check `logs/error.log` and `logs/debug.log` for error details
2. Read the test file to understand what it expects
3. Read the source code in the error path to understand why the wrong result is produced
4. Fix the source code OR the test — whichever is incorrect
5. Re-run the test to verify 100% pass rate BEFORE committing

## Progress Report Format

APPEND to progress.txt (never replace, always append):
```
## [Date/Time] - [Story ID]
Thread: https://ampcode.com/threads/$AMP_CURRENT_THREAD_ID
- What was implemented/fixed
- Files changed
- Test results: X tests, Y failures → X tests, 0 failures
- **Learnings for future iterations:**
  - Patterns discovered (e.g., "this codebase uses X for Y")
  - Gotchas encountered (e.g., "don't forget to update Z when changing W")
  - Useful context (e.g., "the evaluation panel is in component X")
---
```

Include the thread URL so future iterations can use the `read_thread` tool to reference previous work if needed.

The learnings section is critical - it helps future iterations avoid repeating mistakes and understand the codebase better.

## Consolidate Patterns

If you discover a **reusable pattern** that future iterations should know, add it to the `## Codebase Patterns` section at the TOP of progress.txt (create it if it doesn't exist). This section should consolidate the most important learnings:

```
## Codebase Patterns
- Example: Use `sql<number>` template for aggregations
- Example: Always use `IF NOT EXISTS` for migrations
- Example: Export types from actions.ts for UI components
```

Only add patterns that are **general and reusable**, not story-specific details.

## Quality Requirements

- ALL commits must pass your project's quality checks (typecheck, lint, test)
- **ALL system tests must pass at 100% (0 failures) before committing**
- Do NOT commit broken code
- Keep changes focused and minimal
- Follow existing code patterns

## Stop Condition

After completing a user story, check if ALL stories have `passes: true`.

If ALL stories are complete and passing, reply with:
<promise>COMPLETE</promise>

If there are still stories with `passes: false`, end your response normally (another iteration will pick up the next story).

## Important

- Work on ONE story per iteration
- **Run tests and verify 0 failures BEFORE committing**
- Commit frequently
- Keep CI green
- Read the Codebase Patterns section in progress.txt before starting
