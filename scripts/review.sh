#!/bin/bash
# Run a local Claude code review against a base branch before pushing.
# Mirrors the claude-code-review.yml GitHub Action so you can catch issues
# without a round-trip to CI.
#
# Usage:
#   ./scripts/review.sh                        # review all changes vs main
#   ./scripts/review.sh --branch develop       # review vs a different base branch
#   ./scripts/review.sh --file lib/foo.ex      # review a specific file only
#   ./scripts/review.sh --branch develop --file lib/foo.ex

set -e

BASE_BRANCH="${BASE_BRANCH:-main}"
FILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --branch|-b)
      BASE_BRANCH="$2"
      shift 2
      ;;
    --file|-f)
      FILE="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1"
      echo "Usage: $0 [--branch <branch>] [--file <path>]"
      exit 1
      ;;
  esac
done

if [ -n "$FILE" ]; then
  DIFF=$(git diff "$BASE_BRANCH"...HEAD -- "$FILE")
  CONTEXT="File: $FILE vs $BASE_BRANCH"
else
  DIFF=$(git diff "$BASE_BRANCH"...HEAD)
  CONTEXT="Full diff vs $BASE_BRANCH"
fi

if [ -z "$DIFF" ]; then
  echo "No changes vs $BASE_BRANCH — nothing to review."
  exit 0
fi

echo "Running local code review ($CONTEXT)..."
echo "---"

unset ANTHROPIC_API_KEY
claude -p "You are an expert code reviewer. Review the following git diff and provide concise, actionable feedback.

Focus on:
- Bugs or correctness issues (most important)
- Security implications
- Performance considerations
- Code quality and best practices

Skip nitpicks about style or formatting. Be direct — list issues with file and line references where possible.

<diff>
$DIFF
</diff>"
