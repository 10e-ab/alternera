---
description: Check current PR for failing CI, unresolved review threads, AND actionable general comments. Fix issues, commit, push, and resolve threads. Accepts an optional max runs argument.
---

Review the open PR for the current branch and act on any unresolved feedback.

## Arguments

`$ARGUMENTS` may contain an optional number (e.g. `5`) as the max number of times this skill should run when called from a loop.

## Run counter (when max runs is set)

If a max runs number was given in `$ARGUMENTS`:

1. Check/create a counter file at `/tmp/review-pr-runs`:
   - If it doesn't exist, create it with value `1`
   - If it exists, read the value, increment by 1, and write it back
2. If the current run count **exceeds** the max:
   - Use CronList to find the job whose prompt contains `/review-pr`
   - Use CronDelete to cancel it
   - Print "Max runs ($ARGUMENTS) reached. Stopping loop." and stop — do not proceed further
3. Print "Run {count}/{max}" before proceeding

## Steps

1. Find the PR number for the current branch:
   ```
   gh pr list --head $(git branch --show-current) --json number,title,url
   ```

2. Parse owner/repo from:
   ```
   gh repo view --json nameWithOwner
   ```

3. **Check CI status** — this is critical, do NOT skip this step or report "clean" if checks are failing:
   ```
   gh pr checks PR_NUMBER
   ```
   - If ANY check has status `fail`, investigate immediately:
     - Run `gh run view RUN_ID --log-failed` to get the failure details
     - Diagnose the root cause and fix it
     - Commit, push, and wait for CI to re-run before proceeding
   - If checks are `pending` or `in_progress`, note this in the report
   - Only proceed to thread review after CI is passing or pending

4. Fetch all review threads and general comments via GraphQL. Use pagination to ensure **all** items are retrieved — do not stop after the first page.

   **First page:**
   ```
   gh api graphql -f query='
   {
     repository(owner: "OWNER", name: "REPO") {
       pullRequest(number: PR_NUMBER) {
         reviewThreads(first: 100) {
           pageInfo { hasNextPage endCursor }
           nodes {
             id
             isResolved
             comments(first: 10) {
               nodes {
                 id
                 body
                 author { login }
                 path
                 line
                 createdAt
               }
             }
           }
         }
         comments(first: 100) {
           pageInfo { hasNextPage endCursor }
           nodes {
             id
             body
             author { login }
             createdAt
           }
         }
       }
     }
   }'
   ```

   **If `pageInfo.hasNextPage` is true for `reviewThreads` or `comments`, fetch subsequent pages using the cursor until `hasNextPage` is false:**
   ```
   gh api graphql -f query='
   {
     repository(owner: "OWNER", name: "REPO") {
       pullRequest(number: PR_NUMBER) {
         reviewThreads(first: 100, after: "END_CURSOR") {
           pageInfo { hasNextPage endCursor }
           nodes { ... }
         }
         comments(first: 100, after: "END_CURSOR") {
           pageInfo { hasNextPage endCursor }
           nodes { ... }
         }
       }
     }
   }'
   ```

   Accumulate all nodes across pages before proceeding.

5. For each **unresolved** review thread:
   - Read the referenced file and line to understand context
   - Decide: actionable feedback → implement it; disagreement/question → draft a reply
   - Skip threads that are already resolved (`isResolved: true`)

6. **Review general comments for actionable feedback** — do NOT skip this step:
   - Read ALL general comments (the `comments` nodes from step 4)
   - Skip CI bot output that is purely informational (Credo reports with only style warnings, test result summaries)
   - For each comment that contains actionable code review feedback (bug reports, suggestions with file/line references, "Critical:", "Medium:", "Fix:" labels):
     - Check if a **reply already exists** on that comment confirming it was addressed. If yes, skip it.
     - If not yet addressed: read the referenced file and line, implement the fix if valid
   - A comment is considered **addressed** only when a reply exists on it. Changed code alone is not enough — you must reply.

7. If any code changes were made:
   - Run `mix precommit` and fix any issues
   - Commit with a descriptive message referencing the feedback
   - Push the branch

8. Reply to each addressed review thread:
   ```
   gh api graphql -f query='
   mutation {
     addPullRequestReviewThreadReply(input: {
       pullRequestReviewThreadId: "THREAD_ID",
       body: "REPLY_BODY"
     }) {
       comment { id }
     }
   }'
   ```

9. Resolve each addressed thread:
   ```
   gh api graphql -f query='
   mutation {
     resolveReviewThread(input: { threadId: "THREAD_ID" }) {
       thread { isResolved }
     }
   }'
   ```

10. **Reply to each addressed general comment** — this marks the feedback as handled so future runs can skip it:
    ```
    gh api repos/OWNER/REPO/issues/PR_NUMBER/comments \
      -f body="REPLY_BODY" \
      --method POST
    ```
    The reply should summarize what was done (e.g. "Fixed in commit abc1234: updated ON CONFLICT clause, clarified docs, added PG18 note to README.").

11. Report — MUST include ALL of the following:
    - **CI status**: passing / failing / pending (if failing, what was fixed)
    - **Review threads**: found, implemented, replied to, resolved
    - **General comments**: total, actionable items found, items addressed (with reply links)
    - **Verdict**: "PR is clean" ONLY if CI is passing AND 0 unresolved threads AND 0 unaddressed actionable comments. Otherwise state what remains.
