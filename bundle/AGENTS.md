# gch: guide for agents customizing it

<!-- Shipped inside gch.app and copied here at every launch: edits to this file are overwritten.
     Keep your own notes in a different file in this folder. -->

gch is a macOS menu bar app. It shows two tabs:
- **Jobs**: things that progress and finish, such as pipeline runs, Glue jobs, builds and Claude Code sessions.
- **Inbox**: things that arrive and need attention, such as tickets, review requests and articles.

You customize gch by editing files in this folder (`~/.config/gch`). Never edit the app bundle: it's code-signed and replaced on update. You don't need gch's source code.

## Files

| path | what |
|---|---|
| `config.yaml` | the whole configuration. Saving reloads it automatically, no restart needed |
| `transforms/*.jq` | jq programs that reshape a command's raw JSON into gch items |
| `scripts/*.sh` | scripts for sources that need more than one command (make them executable) |
| `AGENTS.md` | this file |
| `~/Library/Application Support/gch/push.json`, `inbox.json` | app state. Don't edit; use the CLI |

If a saved `config.yaml` is invalid, gch keeps the last good config and shows the error at the top of the menu. A broken edit never takes the app down, but it does stop further changes from applying until it's fixed.

## How to add something

Decide two things first:
1. **Tab.** Does it progress and finish? Use Jobs (the default). Does it arrive and need attention? Add `view: inbox`.
2. **How data gets in:**
   - A CLI can print it as JSON: use `command:`.
   - It's a JSON HTTP endpoint: use `url:`.
   - A script or hook reports it as it happens: use `type: push` and call the `gch` CLI from the script.

Then:
1. **Run the raw command and read its JSON.** Don't guess field names.
2. **Write the transform** in `transforms/<name>.jq`, or inline for a one-liner.
3. **Test the whole pipeline in a terminal:**
   ```sh
   <command> | jq -f ~/.config/gch/transforms/<name>.jq | jq '.items // . | .[0:3]'
   ```
4. **Add the source to `config.yaml`.** Use 2-space indentation, with `- id:` under `sources:`. Add a one-line comment above it saying what it shows.
5. **Verify:**
   ```sh
   gch refresh <id>            # poll now
   gch ls <id> --json          # items and any source error (Jobs)
   gch inbox ls --all <id>     # entries (Inbox)
   ```
   An empty Jobs source is often correct. Finished items hide after `hideFinishedAfter`.

Before you overwrite `config.yaml`, keep a copy, and tell the user where it is.

## config.yaml reference

```yaml
hideFinishedAfter: 1h          # hide succeeded/failed/stopped items after this (omit = never)

inbox:
  keepFor: 30d                 # inbox entries leave this long after they first appeared (min 1m)

notifications:
  enabled: true
  states: [succeeded, failed, waiting]   # notify when an item enters one of these states

push:
  enabled: true
  host: 127.0.0.1
  port: 47800
  # token: secret              # then requests need "Authorization: Bearer secret"

# shell: /bin/zsh              # shell for commands and transforms
# loginShell: false            # true = source the user's profile (slower)
# path: /opt/custom/bin        # extra PATH entries; Homebrew and ~/.local/bin are already included
# env: {AWS_REGION: us-east-1} # env for every command

sources:
  - id: my-source              # required, unique; letters, digits, . _ -; max 64 chars
    name: My source            # display name (default: id)
    view: jobs                 # jobs | inbox
    type: command              # command | http | push; inferred: command if `command`, http if `url`, else push
    enabled: true

    command: some-cli list -o json      # command source
    env: {AWS_PROFILE: prod}            # env for this source

    url: https://example.com/api        # http source
    method: GET
    headers: {Authorization: "Bearer ${env:TOKEN}"}
    body: '{"q": 1}'

    transform: jq -f ~/.config/gch/transforms/x.jq   # raw output on stdin → gch JSON on stdout
    interval: 30s              # default 30s, min 1s; units ms s m h d
    timeout: 30s               # default 30s

    backfill: 100              # inbox: first sync shows the newest N existing items unread, archives the rest
    onGone: auto               # inbox: auto | keep | drop (see below)
    notify: true               # inbox: one notification per sync with new entries
```

Rules:
- **Unknown keys are ignored silently.** A typo such as `on_gone:` or `intervall:` quietly falls back to the default. The keys are camelCase.
- **Validation rejects the whole file** if an id is duplicated or invalid, a `command` source has no `command`, an `http` source has no `url`, `interval` < 1s, or `backfill` < 0.
- `${env:NAME}` expands only in `url`, `headers` and `body`. In `command` and `transform`, use shell `$NAME`.
- **gch is a GUI app and doesn't load the user's shell profile.** Tools outside Homebrew and `~/.local/bin` need `path:`. Credentials need `env:` or `loginShell: true`. Keep secrets in env vars, not inline.
- **A source that fails** (non-zero exit, timeout, bad JSON, HTTP error) shows the error and keeps its last good items.

## Item JSON

After `transform`, a source prints one of:
- `{"items": [...]}`
- a bare array
- one item object
- nothing, which means no items

Every item needs an `id`, a string or an integer, unique within its source.

**Jobs items**

| field | notes |
|---|---|
| `title` | defaults to `id` |
| `state` | `queued` `running` `waiting` `succeeded` `failed` `stopped` `unknown`. Case doesn't matter, and common provider values map automatically (`STARTING`, `IN_PROGRESS`, `TIMEOUT`, `ERROR`, `done`, `canceled`, `idle`, …) |
| `progress` | 0–1; a value > 1 is read as a percent; `null` = spinner |
| `startedAt` `finishedAt` `eta` | ISO 8601 with any offset and any fraction digits, or epoch seconds/ms |
| `subtitle` `detail` | secondary lines |
| `url` | opened on click and from the notification |
| `ttl` | push only: seconds after the last update before the item expires |

- **List finished items too, not only running ones.** An item that vanishes while running never reaches `succeeded` or `failed`, so it never notifies. `hideFinishedAfter` takes care of old ones.
- **When the provider has no percentage**, estimate it as elapsed time ÷ the average duration of recent successful runs of the same job, capped at 0.99. See `transforms/glue.jq` and `transforms/ado-pipelines.jq`.

**Inbox items**

`state` and `progress` are ignored.

| field | notes |
|---|---|
| `id` | must be **stable** across polls: the upstream id or URL. A changing id makes every poll look new |
| `title` `subtitle` `detail` `author` | |
| `url` | clicking opens it and marks the entry read |
| `date` | sort key |
| `version` | optional. When this string changes, the entry turns unread and notifies again. Build it only from what *other people or CI* did (their votes, their latest comment time, the latest failed build), never from the user's own actions |

An inbox source reports a **snapshot** of what exists now, and gch tracks what is new. `onGone` controls what happens when an id disappears:
- `auto`: unread entries stay (dimmed) and read ones go.
- `keep`: entries stay until `keepFor`.
- `drop`: entries go at once. Good for "needs action" lists.

Removing a source, or its `view: inbox`, forgets its inbox state.

## Push: the `gch` CLI

Scripts report progress themselves. The CLI starts the app if it isn't running. A push source needs no config entry, but adding one (`type: push`) sets its display name and position.

```sh
gch start <source> <id> --title "Nightly backup"            # running, timer starts
gch set   <source> <id> --progress 3/10 --detail "volume 3" --eta 4m
gch done  <source> <id> --ttl 1h                             # succeeded, notifies
gch fail  <source> <id> --detail "disk full"                 # failed, notifies
gch rm    <source> [<id>]
gch run --source ci --id deploy --title "Deploy" -- ./deploy.sh   # wraps a command; exit code → state
some-script | gch set <source> --stdin [--replace]           # item JSON on stdin

gch ls [source] [--json]       # what the app shows
gch refresh [source]           # poll now
gch inbox [ls --all] [source]  # inbox entries
gch inbox read|unread|archive <source> [<id>]
gch status                     # is the app running?
gch --help, gch <cmd> --help
```

Value formats:
- `--progress`: `0.4`, `40%`, `3/10` or `none`
- `--eta`: `10m` or an ISO time
- `--started`: `now`, an ISO time or epoch
- `--ttl`: `30m`

Push to an inbox source with `gch set <source> <id> --title ... --url ...`, and set `view: inbox` on that source in the config.

HTTP API, for things that can't run the binary: `POST http://127.0.0.1:47800/v1/sources/<source>/items` with an item, an array or `{"items": [...]}`. It upserts: a missing field keeps its value and `null` clears it. `PUT` replaces the whole source. `GET /v1/items` lists everything.

**Claude Code sessions:** `gch hook claude`, registered for the events `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `Notification`, `Stop` and `SessionEnd` in `~/.claude/settings.json`, shows each session in the `claude` source. It never blocks Claude.

## Examples

```yaml
  # Jobs: poll a CLI, reshape with a transform file
  - id: glue
    name: AWS Glue
    command: |
      for j in job-a job-b; do aws glue get-job-runs --job-name "$j" --max-results 5 --output json; done
    transform: jq -s -f ~/.config/gch/transforms/glue.jq     # -s: several JSON docs → one array
    interval: 30s
    env: {AWS_PROFILE: default, AWS_REGION: us-east-1}

  # Jobs: HTTP endpoint with a one-line transform
  - id: builds
    url: http://localhost:8080/jobs
    headers: {Authorization: "Bearer ${env:BUILD_TOKEN}"}
    transform: jq '{items: [.jobs[] | {id: (.id|tostring), title: .name, state: .status, progress, url}]}'
    interval: 10s

  # Inbox: GitHub review requests
  - id: reviews
    name: Review requests
    view: inbox
    command: gh search prs --review-requested=@me --state open --json number,title,url,updatedAt,repository
    transform: jq '[.[] | {id: .url, title, url, subtitle: .repository.nameWithOwner, date: .updatedAt}]'
    interval: 5m

  # Inbox: a script that computes `version` so entries come back when others act
  - id: ado-prs
    view: inbox
    command: ~/.config/gch/scripts/ado-pr-blockers.sh
    interval: 10m
    timeout: 120s
    onGone: drop

  # Push: items come from scripts calling `gch start/set/done crawler ...`
  - id: crawler
    name: Articles
    view: inbox
    type: push
```

The scripts and transforms already in `transforms/` and `scripts/` are working examples. Read them before writing a new one for the same provider.

## Pitfalls

- **Rate-limited APIs** (GitHub search, Azure DevOps): poll every 5m or more for inbox sources. For Jobs sources, 30s is fine for a single call.
- **Slow CLIs** (`az` and `aws` start in about 1–2 s): raise `timeout` for scripts that make several calls. Cache slow lookups in the script.
- **Several JSON documents** from one command: slurp them with `jq -s`.
- **Large first sync of an inbox source**: use `backfill: 0` to show only items that arrive after the source is added.
