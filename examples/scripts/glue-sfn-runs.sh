#!/bin/bash
# Prints `aws glue get-job-runs` output for every Glue job referenced by a
# Step Functions state machine (one JSON document per job; pipe to
# `jq -s -f glue.jq`).
#
#   glue-sfn-runs.sh <state-machine-name-or-arn> [max-results]
#
# The job list is read from the state machine definition and cached for
# 10 minutes, so jobs added to the pipeline show up automatically.
set -euo pipefail

sm="${1:?usage: glue-sfn-runs.sh <state-machine-name-or-arn> [max-results]}"
max="${2:-5}"

if [[ "$sm" != arn:* ]]; then
  account=$(aws sts get-caller-identity --query Account --output text)
  region=${AWS_REGION:-${AWS_DEFAULT_REGION:-$(aws configure get region)}}
  sm="arn:aws:states:${region}:${account}:stateMachine:${sm}"
fi

cache_dir="${TMPDIR:-/tmp}/gch-glue-sfn"
mkdir -p "$cache_dir"
cache="$cache_dir/$(echo -n "${AWS_PROFILE:-default}:$sm" | shasum | cut -c1-16).jobs"

if [[ ! -s "$cache" || -n "$(find "$cache" -mmin +10 2>/dev/null)" ]]; then
  aws stepfunctions describe-state-machine --state-machine-arn "$sm" \
      --query definition --output text |
    jq -r '[.. | objects
             | select((.Resource? // "") | tostring | test("^arn:aws:states:::glue:startJobRun"))
             | .Parameters.JobName? // .Arguments.JobName? // empty
             | strings] | unique[]' > "$cache.tmp"
  mv "$cache.tmp" "$cache"
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
i=0
while IFS= read -r job; do
  [[ -z "$job" ]] && continue
  aws glue get-job-runs --job-name "$job" --max-results "$max" --output json > "$out/$i.json" &
  i=$((i + 1))
done < "$cache"

status=0
wait || status=$?
# wait with no args returns 0; check each output instead.
for f in "$out"/*.json; do
  [[ -s "$f" ]] || { echo "get-job-runs failed for a job" >&2; status=1; continue; }
  cat "$f"
done
exit $status
