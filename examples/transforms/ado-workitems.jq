# Azure DevOps work items (`az boards query -o json`) → gch inbox items.
# Works with any WIQL that selects Title, State, WorkItemType, ChangedDate, ChangedBy.
[.[] | .fields as $f | {
  id: (.id | tostring),
  title: "#\(.id) \($f["System.Title"])",
  subtitle: ([$f["System.WorkItemType"], $f["System.State"]] | map(select(.)) | join(" · ")),
  author: $f["System.ChangedBy"].displayName?,
  date: $f["System.ChangedDate"],
  url: (.url | sub("/_apis/wit/workItems/"; "/_workitems/edit/"))
}]
