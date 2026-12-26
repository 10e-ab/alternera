#!/usr/bin/env bash
# Sends what changed in one tenant of a source installation to the same
# tenant of a target installation, with the alternera CLI alone.
#
#   scripts/alternera_sync.sh SOURCE_CONTEXT TARGET_CONTEXT TENANT [SINCE]
#
# SOURCE_CONTEXT and TARGET_CONTEXT are CLI contexts (`alternera context
# add`, `alternera login`). TENANT is the tenant's name or slug, the same on
# both sides; the target's is created when it is missing (it is there when
# a tenant's id, name or slug is TENANT, whatever the case of the letters). SINCE is a time
# (2026-12-24T08:00:00Z) or a duration (24h); left out, the script takes the
# time of its last successful run from its state file, and everything on the
# first run.
#
# One way only: source to target. A record deleted on the source stays on
# the target, and a record changed on both sides is overwritten by the
# source's.
#
# Environment: ALTERNERA_BIN (default: alternera), ALTERNERA_SYNC_STATE
# (default: ~/.local/state/alternera-sync), ALTERNERA_SYNC_MODE (default:
# update_existing), ALTERNERA_SYNC_SECRETS (a file of KEY=value lines, the
# target's secret variables), ALTERNERA_SYNC_OVERLAP_SECONDS (default: 300,
# how far the next run reaches back before this one's start), DRY_RUN=1 to
# preview the imports and change nothing (when the target has no such
# tenant yet, it lists what the source would send, without a preview).
set -euo pipefail

if [ $# -lt 3 ]; then
  sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
  exit 64
fi

source_context=$1
target_context=$2
tenant=$3
since=${4:-}

bin=${ALTERNERA_BIN:-alternera}
state_dir=${ALTERNERA_SYNC_STATE:-$HOME/.local/state/alternera-sync}
mode=${ALTERNERA_SYNC_MODE:-update_existing}
# The names go into the file's name with everything but letters, digits,
# dot, dash and underscore replaced: a tenant "Sales/EU" must not name a
# folder.
state_name=$(printf '%s' "$source_context--$target_context--$tenant" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')
state_file="$state_dir/$state_name.since"

# What a later kind names comes first: an API definition's releases hold the
# schema versions a pipeline step names (common/HealthResponse@^1.0), a
# test names a pipeline, a spec and a request name pipelines and systems.
kinds=(schemas apis systems people pipelines tests recipes specs requests)

src() { "$bin" --context "$source_context" --tenant "$tenant" "$@"; }
tgt() { "$bin" --context "$target_context" --tenant "$tenant" "$@"; }

ids_of() {
  python3 -c 'import json, sys
for row in json.load(sys.stdin):
    print(row["id"])'
}

if [ -z "$since" ] && [ -f "$state_file" ]; then
  since=$(cat "$state_file")
fi

# Where the next run starts from: the time before the lists are read, so
# that a change made while the script runs is sent by the next run, less an
# overlap, because the source stamps a change by its own clock, which may
# run behind this machine's. A record in the overlap is sent twice, which
# changes nothing the second time.
overlap=${ALTERNERA_SYNC_OVERLAP_SECONDS:-300}
started=$(OVERLAP="$overlap" python3 -c 'import datetime, os
at = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=int(os.environ["OVERLAP"]))
print(at.strftime("%Y-%m-%dT%H:%M:%SZ"))')

# The source first: a tenant it does not have, or a key that may not read
# it, must stop the script before anything is created on the target.
src pipelines list --output json >/dev/null

# The list, not `tenants get`: a target that cannot be reached must stop the
# script here, not look like a tenant that is missing.
target_tenants=$("$bin" --context "$target_context" tenants list --output json)

if ! TENANT="$tenant" python3 -c 'import json, os, sys
want = os.environ["TENANT"].lower()
rows = json.load(sys.stdin)
sys.exit(0 if any(want in (str(r.get(k, "")).lower() for k in ("id", "name", "slug")) for r in rows) else 1)' <<<"$target_tenants"; then
  if [ -z "${DRY_RUN:-}" ]; then
    echo "creating tenant $tenant on $target_context"
    "$bin" --context "$target_context" tenants create "$tenant"
  else
    # Nothing to preview an import against: the dry run lists what the
    # source would send and says that all of it would be created.
    echo "tenant $tenant is not on $target_context: a real run creates it, and every record below with it"
    target_missing=1
  fi
fi

# An import on the target, or under a dry run with no tenant there yet, a
# line saying it was left out.
tgt_import() {
  if [ -n "${target_missing:-}" ]; then
    echo "  not previewed: the tenant is not on $target_context yet"
  else
    tgt "$@"
  fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# What the records lean on and no list reports changes of: the environments
# and variables, the clients pipelines act as (without their credentials),
# the reverse sites API definitions are served on, the request types. They
# go whole, every run. Secret variables travel without their values:
# ALTERNERA_SYNC_SECRETS names a file of KEY=value lines for the target.
base_groups=(environments variables usage_plans trusted_issuers clients reverse_sites request_types)
base_args=()
for group in "${base_groups[@]}"; do base_args+=(--group "$group"); done

echo "base: ${base_groups[*]}"
src export "${base_args[@]}" --out "$work/base.zip"
base_import=(import "$work/base.zip" --mode "$mode" --yes)
[ -n "${ALTERNERA_SYNC_SECRETS:-}" ] && base_import+=(--secrets "$ALTERNERA_SYNC_SECRETS")
[ -n "${DRY_RUN:-}" ] && base_import+=(--dry-run)
tgt_import "${base_import[@]}"

sent=0
for kind in "${kinds[@]}"; do
  list_args=(list --output json)
  [ -n "$since" ] && list_args+=(--updated-since "$since")

  # Into a variable first: a list that fails must stop the script, not read
  # as nothing changed (a process substitution hides its exit status).
  rows=$(src "$kind" "${list_args[@]}")
  listed=$(ids_of <<<"$rows")

  ids=()
  while IFS= read -r id; do
    [ -n "$id" ] && ids+=("$id")
  done <<<"$listed"

  if [ ${#ids[@]} -eq 0 ]; then
    echo "$kind: nothing changed"
    continue
  fi

  file="$work/$kind.zip"
  echo "$kind: ${#ids[@]} changed"
  src "$kind" export "${ids[@]}" --out "$file"

  import_args=(import "$file" --mode "$mode" --yes)
  [ -n "${DRY_RUN:-}" ] && import_args+=(--dry-run)
  tgt_import "$kind" "${import_args[@]}"

  sent=$((sent + ${#ids[@]}))
done

if [ -z "${DRY_RUN:-}" ]; then
  mkdir -p "$state_dir"
  echo "$started" > "$state_file"
  echo "done: $sent records sent from $source_context to $target_context (tenant $tenant)"
else
  echo "dry run: $sent records would be sent from $source_context to $target_context (tenant $tenant), nothing changed"
fi
