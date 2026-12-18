# Maps `az pipelines runs list -o json` output to gch Jobs items.
#
#   command: az pipelines runs list --requested-for "$(az account show --query user.name -o tsv)" --top 30 -o json
#   transform: jq -f ~/.config/gch/transforms/ado-pipelines.jq
#
# Include completed runs in the list (don't filter with --status inProgress): a run that
# vanishes from the output never reaches succeeded/failed, so gch can't notify about it.
# hideFinishedAfter hides old ones.
#
# ADO reports no percentage, so progress for a running run is estimated from elapsed
# time vs. the average duration of that pipeline's successful runs in the same list
# (capped at 99%). Without successful history, progress stays indeterminate.

# ADO timestamps look like 2026-12-17T18:05:24.546090+00:00.
def epoch:
  if type == "number" then .
  elif type == "string" then
    capture("^(?<dt>\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2})(\\.\\d+)?(?<tz>Z|[+-]\\d{2}:?\\d{2})?$") as $m
    | ($m.dt + "Z" | fromdateiso8601)
      - (if ($m.tz // "Z") == "Z" then 0
         else ($m.tz | gsub(":"; "")) as $tz
           | (($tz[1:3] | tonumber) * 3600 + ($tz[3:5] | tonumber) * 60) * (if $tz[0:1] == "-" then -1 else 1 end)
         end)
  else null end;

def avg: if length == 0 then null else add / length end;

def duration: if .startTime and .finishTime then (.finishTime | epoch) - (.startTime | epoch) else null end;

def state:
  if .status == "completed" then
    { succeeded: "succeeded", partiallySucceeded: "succeeded", failed: "failed", canceled: "stopped" }[.result // ""]
    // "unknown"
  elif .status == "notStarted" or .status == "postponed" then "queued"
  elif .status == "inProgress" or .status == "cancelling" then "running"
  else "unknown" end;

def branch:
  if .triggerInfo["pr.number"] then "PR !\(.triggerInfo["pr.number"])"
  else (.sourceBranch // "" | sub("^refs/heads/"; "")) end;

. as $runs
| ( reduce ($runs[] | select(.result == "succeeded") | {d: .definition.id, t: duration} | select(.t != null and .t > 0)) as $r
      ({}; .[$r.d | tostring] += [$r.t])
    | map_values(avg) ) as $avg
| { items: [ $runs[] |
    ($avg[.definition.id | tostring]) as $typical
    | (.startTime | epoch) as $start
    | state as $state
    | {
        id: (.id | tostring),
        title: .definition.name,
        subtitle: ([branch, .reason] | map(select(. != null and . != "")) | join(" · ")),
        state: $state,
        startedAt: (.startTime // .queueTime),
        finishedAt: .finishTime,
        progress: (if $state == "running" and $typical != null and $start != null
                   then [ (now - $start) / $typical, 0.99 ] | min
                   else null end),
        detail: ([ "#\(.buildNumber)",
                   (if .result == "partiallySucceeded" then "partially succeeded" else null end),
                   (if .status == "cancelling" then "cancelling" else null end),
                   (if $state == "running" and $typical != null then "typical run \(($typical / 60) | floor)m" else null end) ]
                 | map(select(. != null)) | join(" · ")),
        url: ((.url | capture("^(?<org>https://[^/]+/[^/]+)/").org) + "/\(.project.name | @uri)/_build/results?buildId=\(.id)")
      }
  ] }
