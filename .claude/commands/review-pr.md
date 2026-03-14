---
description: Check current PR for unresolved review threads, implement relevant feedback, commit, push, and resolve threads. Accepts an optional max runs argument.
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

3. Fetch all review threads and general comments via GraphQL. Use pagination to ensure **all** items are retrieved — do not stop after the first page.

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

4. For each **unresolved** review thread:
   - Read the referenced file and line to understand context
   - Decide: actionable feedback → implement it; disagreement/question → draft a reply
   - Skip threads that are already resolved (`isResolved: true`)

5. If any code changes were made:
   - Run `mix precommit` and fix any issues
   - Commit with a descriptive message referencing the feedback
   - Push the branch

6. Reply to each addressed thread:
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

7. Resolve each addressed thread:
   ```
   gh api graphql -f query='
   mutation {
     resolveReviewThread(input: { threadId: "THREAD_ID" }) {
       thread { isResolved }
     }
   }'
   ```

8. Report: threads found, implemented, replied to, resolved.
