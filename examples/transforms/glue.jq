# Maps `aws glue get-job-runs` output to gch items.
#
# Use with -s (slurp) so it works for one job or several concatenated responses:
#   command: aws glue get-job-runs --job-name etl-daily --max-results 5 --output json
#   transform: jq -s -f ~/.config/gch/transforms/glue.jq
#
#   command: for j in etl-daily etl-hourly; do aws glue get-job-runs --job-name "$j" --max-results 5 --output json; done
#   transform: jq -s -f ~/.config/gch/transforms/glue.jq
#
# Glue reports no percentage, so progress for a RUNNING run is estimated from
# elapsed time vs. the average duration of that job's recent successful runs
# (capped at 99%). With no successful history, progress stays indeterminate.

# AWS CLI timestamps look like 2026-12-01T16:12:00.123000+07:00 (or epoch numbers).
def epoch:
  if type == "number" then .
  elif type == "string" then
    capture("^(?<dt>\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2})(\\.\\d+)?(?<tz>Z|[+-]\\d{2}:?\\d{2})?$") as $m
    | ($m.dt + "Z" | fromdateiso8601)
      - (if ($m.tz // "Z") == "Z" then 0
         else ($m.tz | gsub(":"; "")) as $tz
           | ($tz[0:1]) as $sign
           | (($tz[1:3] | tonumber) * 3600 + ($tz[3:5] | tonumber) * 60) * (if $sign == "-" then -1 else 1 end)
         end)
  else null end;

def avg: if length == 0 then null else add / length end;

[ .[] | .JobRuns // [] ] | add // []
| . as $runs
| ( reduce ($runs[] | select(.JobRunState == "SUCCEEDED" and (.ExecutionTime // 0) > 0)) as $r
      ({}; .[$r.JobName] += [$r.ExecutionTime])
    | map_values(avg) ) as $avg
| { items: [ $runs[] |
    ($avg[.JobName]) as $typical
    | (.StartedOn | epoch) as $start
    | {
        id: .Id,
        title: .JobName,
        subtitle: ([ "Glue",
                     (if .WorkerType then "\(.WorkerType) × \(.NumberOfWorkers // "?")" else null end),
                     (if (.Attempt // 0) > 0 then "attempt \(.Attempt + 1)" else null end) ]
                   | map(select(. != null)) | join(" · ")),
        state: .JobRunState,
        startedAt: .StartedOn,
        finishedAt: .CompletedOn,
        progress: (if .JobRunState == "RUNNING" and $typical != null and $start != null
                   then [ (now - $start) / $typical, 0.99 ] | min
                   else null end),
        detail: (.ErrorMessage
                 // (if .JobRunState == "RUNNING" and $typical != null
                     then "typical run \(($typical / 60) | floor)m"
                     else null end)),
        url: "https://console.aws.amazon.com/gluestudio/home#/editor/job/\(.JobName | @uri)/runs"
      }
  ] }
