---
name: gch-add-source
description: Add or change a gch source in ~/.config/gch/config.yaml, so it shows up as a Jobs item (progress of runs, builds, deploys) or an Inbox entry (new tickets, PRs, review requests, articles). Use when the user asks to track, watch, monitor or get notified about something in gch, the menu bar app, the Jobs tab or the Inbox tab.
---

# Add a Jobs or Inbox source to gch

gch reads `~/.config/gch/config.yaml`. Every entry under `sources:` is one group in the popover. Saved changes reload by themselves, so nothing needs a restart. If the new file is invalid, gch keeps the last good config and shows the error at the top of the menu.

The ground truth is `Sources/GchCore/Config.swift` (`SourceConfig`, `AppConfig.validate()`) and `Sources/GchCore/Item.swift` (item fields). Check them if anything here looks out of date.

## 1. Pick the tab and the way data arrives

| Question | Answer → setting |
|---|---|
| Does the thing **progress** and then finish (job run, build, deploy, long script)? | Jobs tab: `view: jobs` (the default, so leave it out) |
| Does the thing **arrive** and need your attention (ticket, PR, review request, article)? | Inbox tab: `view: inbox` |
| Can a CLI print it as JSON? | `command:` (type `command`) |
| Is it a JSON HTTP endpoint? | `url:` (type `http`) |
| Does a script or hook report it as it happens? | `type: push`, and the script calls `gch start/set/done` |

`type` is inferred: `command` if `command` is set, otherwise `http` if `url` is set, otherwise `push`. Write it out only for `push`.

## 2. Source fields

```yaml
sources:
  - id: my-source          # required; letters, digits, . _ -; max 64 chars; unique
    name: My source        # display name; defaults to id
    view: jobs             # jobs | inbox
    type: command          # command | http | push (usually inferred)
    enabled: true          # false hides the source and stops polling

    # command sources
    command: some-cli list --output json     # run with `shell` (default /bin/zsh)
    env: {AWS_PROFILE: prod}                 # extra env for this source only

    # http sources
    url: https://example.com/api/things
    method: GET
    headers: {Authorization: "Bearer ${env:TOKEN}"}
    body: '{"query": "..."}'

    # both polled types
    transform: jq '...'    # reshape raw output into gch JSON (stdin → stdout)
    interval: 30s          # default 30s, minimum 1s; units ms s m h d
    timeout: 30s           # default 30s

    # inbox only
    backfill: 100          # first sync: newest N existing items show unread, the rest are archived
    onGone: auto           # auto | keep | drop
    notify: true           # one notification per sync ("4 new in My source")
```

Rules that `validate()` enforces (any violation rejects the whole file):
- The `id` is valid and unique.
- A `command` source has a non-empty `command`, and an `http` source has a non-empty `url`.
- `interval` ≥ 1s, `backfill` ≥ 0, top-level `inbox.keepFor` ≥ 1m.

**Unknown keys are ignored silently.** A typo like `intervall:` or `on_gone:` makes gch fall back to the default without any error. Spell the keys exactly as shown above (camelCase: `onGone`, `keepFor`, `hideFinishedAfter`).

`${env:NAME}` expands only in `url`, `headers` and `body`. In `command` and `transform`, use ordinary shell `$NAME`. gch is a GUI app and doesn't load your shell profile. Homebrew and `~/.local/bin` are on PATH automatically; add anything else with the top-level `path:`. Set credentials with `env:` or `loginShell: true` (slower).

## 3. Output the source must produce

The command or HTTP response, after `transform`, must print **one** of:
- `{"items": [...]}`
- a bare array
- a single item object
- empty output, which means no items

Each item needs an `id` (a string or an integer) that is unique within the source. `title` defaults to `id`.

### Jobs items

| field | notes |
|---|---|
| `state` | `queued` `running` `waiting` `succeeded` `failed` `stopped` `unknown`. Case doesn't matter and aliases are mapped (`STARTING`, `TIMEOUT`, `ERROR`, `done`, `cancelled`, `idle`, …), so raw provider states usually work as they are |
| `progress` | 0–1, or a value > 1 read as a percent. `null` or absent = indeterminate spinner |
| `startedAt` `finishedAt` `eta` | ISO 8601 (any offset) or epoch seconds/ms |
| `subtitle` `detail` `url` | `url` opens on click and from the notification |

Notifications fire on a transition into `notifications.states` (default: succeeded, failed, waiting). `hideFinishedAfter` hides finished items.

### Inbox items

`state` and `progress` are ignored. Use these:

| field | notes |
|---|---|
| `id` | **stable** identity (URL, ticket key, PR number). If it changes, the entry shows up as new |
| `title` `subtitle` `detail` `url` `author` | `url` opens on click and marks the entry read |
| `date` | sort key; ISO 8601 or epoch |
| `version` | optional. When the string changes, the entry turns unread again and notifies "Updated". Put in it **only what other people or CI did** (votes, others' latest comment time, failed build id). Leave out your own actions, or your own replies will flag the entry. No `version` = the entry is new once |

An inbox source reports what exists **now**, as a snapshot. gch diffs it against what it has seen. `onGone` decides what happens when an id drops out:
- `auto`: unread entries stay (dimmed) and read ones go.
- `keep`: everything stays until `inbox.keepFor`.
- `drop`: the entry leaves at once. Good for "needs action" lists, such as PRs that are blocked until they can merge.

## 4. Write it

1. Run the raw command first and look at its JSON. Don't guess field names.
2. Write the `transform`. Prefer `jq`. Use a file under `~/.config/gch/transforms/` once it's longer than one line, and a script under `~/.config/gch/scripts/` once the logic needs several API calls (see `examples/scripts/ado-pr-blockers.sh`).
3. Test the full pipeline in a terminal before saving the config:
   ```sh
   <command> | <transform> | jq '(.items // .) | if type=="array" then .[0:3] else . end'
   ```
   Check that every item has an `id`, the ids stay the same across runs (inbox), and the dates parse.
4. Add the entry to `~/.config/gch/config.yaml` and keep the existing indentation (2 spaces, `- id:` under `sources:`).
5. Verify:
   ```sh
   gch refresh <id>          # poll now
   gch ls <id> --json        # Jobs: what the app shows, including a source error
   gch inbox ls --all <id>   # Inbox: entries that aren't archived
   ```
   If nothing shows, open the menu. A config error is shown at the top, and a failing source shows its error and keeps its last good items.

The first sync of a new inbox source marks only the newest `backfill` items unread. Set `backfill: 0` to start empty and see only items that arrive later.

## Templates

### Jobs: poll a CLI

```yaml
  - id: glue-etl
    name: Glue · etl-daily
    command: aws glue get-job-runs --job-name etl-daily --max-results 5 --output json
    transform: jq -s -f ~/.config/gch/transforms/glue.jq
    interval: 30s
    timeout: 20s
    env: {AWS_PROFILE: prod}
```

### Jobs: poll an HTTP endpoint

```yaml
  - id: builds
    name: CI builds
    url: http://localhost:8080/jobs
    headers:
      Authorization: Bearer ${env:BUILD_TOKEN}
    transform: jq '{items: [.jobs[] | {id: (.id|tostring), title: .name, state: .status, progress, url: .link}]}'
    interval: 10s
```

### Jobs: pushed by your own script

```yaml
  - id: backup
    name: Backups
    type: push
```
The script then runs `gch start backup nightly --title "Nightly"`, then `gch set backup nightly --progress 3/10`, then `gch done backup nightly --ttl 1h`. Or wrap any command: `gch run --source backup --id nightly -- ./backup.sh`. A push source needs no config at all. The entry only sets its name and position.

### Inbox: GitHub review requests

```yaml
  - id: reviews
    name: Review requests
    view: inbox
    command: gh search prs --review-requested=@me --state open --json number,title,url,updatedAt,repository
    transform: jq '[.[] | {id: .url, title, url, subtitle: .repository.nameWithOwner, date: .updatedAt}]'
    interval: 5m
    onGone: auto
```

### Inbox: Azure DevOps work items

```yaml
  - id: ado-mentions
    name: ADO · mentions
    view: inbox
    command: az boards query --wiql "SELECT [System.Id],[System.Title],[System.State],[System.WorkItemType],[System.ChangedDate],[System.ChangedBy] FROM WorkItems WHERE [System.AssignedTo] = @Me AND [System.State] <> 'Closed' ORDER BY [System.ChangedDate] DESC" -o json
    transform: jq -f ~/.config/gch/transforms/ado-workitems.jq
    interval: 10m
    timeout: 60s
```

### Inbox: things needing action, with re-notify on change

```yaml
  - id: ado-prs
    name: My blocked PRs
    view: inbox
    command: ~/.config/gch/scripts/ado-pr-blockers.sh
    interval: 10m
    timeout: 120s
    onGone: drop        # unblocked or merged = gone
```
The script emits a `version` built from reviewer votes, others' latest comment and the latest failed build, so the entry comes back only when someone else moves it.

### Inbox: pushed (crawler, webhook relay)

```yaml
  - id: crawler
    name: Articles
    view: inbox
    type: push
```
Push with `gch set crawler <id> --title "..." --url "..."`. You can also POST `{"id":..., "title":..., "url":..., "date":...}` to `http://127.0.0.1:47800/v1/sources/crawler/items`.

## Pitfalls

- **Unstable inbox ids** (an index, or a timestamp of the run) make every poll look new. Use the upstream's own id or URL.
- **Numeric ids**: integers are accepted and stringified, but fractional numbers are not. `tostring` in jq is the safe habit.
- **Paged or multiple responses**: concatenate them in `command` and slurp with `jq -s` (see `glue.jq`).
- **Slow commands**: raise `timeout`. When a command times out, the source shows an error and keeps its last items.
- **Short intervals against rate-limited APIs** (ADO, GitHub search): use 5m or more for inbox sources.
- **Removing a source**, or its `view: inbox`, forgets all its inbox state. Re-adding it starts with a fresh backfill.
- **Secrets**: keep tokens in env (`${env:...}` or `$VAR`), not inline in `config.yaml`.
