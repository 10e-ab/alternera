---
description: Check current PR for unresolved review threads, implement relevant feedback, commit, push, and resolve threads.
---

Review the open PR for the current branch and act on any unresolved feedback.

## Steps

1. Find the PR number for the current branch:
   ```
   gh pr list --head $(git branch --show-current) --json number,title,url
   ```

2. Fetch all review threads and general comments via GraphQL:
   ```
   gh api graphql -f query='
   {
     repository(owner: "OWNER", name: "REPO") {
       pullRequest(number: PR_NUMBER) {
         reviewThreads(first: 50) {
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
         comments(first: 50) {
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
   Parse owner/repo from `gh repo view --json nameWithOwner`.

3. For each **unresolved** review thread:
   - Read the referenced file and line to understand context
   - Decide: actionable feedback → implement it; disagreement/question → draft a reply
   - Skip threads that are already resolved (`isResolved: true`)

4. If any code changes were made:
   - Run `mix precommit` and fix any issues
   - Commit with a descriptive message referencing the feedback
   - Push the branch

5. Reply to each addressed thread using GraphQL mutation:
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

6. Resolve each addressed thread:
   ```
   gh api graphql -f query='
   mutation {
     resolveReviewThread(input: { threadId: "THREAD_ID" }) {
       thread { isResolved }
     }
   }'
   ```

7. Report a summary: how many threads found, how many implemented, how many replied to, how many resolved.
