# gch

macOS menu bar app that shows progress of arbitrary things: AWS Glue job runs, Claude Code sessions, builds, anything that can print JSON or call an HTTP endpoint.

- **Pull**: gch polls *command* and *HTTP* sources on an interval, optionally reshaping output with a `transform` (e.g. jq).
- **Push**: scripts and hooks call the `gch` CLI (`gch start / set / done / run`). No API client needed.
- Menu bar ring shows aggregate progress + active count; orange dot = something waiting on you; red dot = new failure or a broken source.
- Notifications on transitions (default: → succeeded / failed / waiting). Click opens the item's `url`.

Requires macOS 14+. `jq` recommended for transforms.

## Build & install

No Xcode needed (Command Line Tools are enough).

```sh
make test      # unit tests
make install   # build/gch.app → ~/Applications, `gch` CLI → ~/.local/bin, examples → ~/.config/gch
open ~/Applications/gch.app   # or just run any gch command: the CLI starts the app if needed
```

First launch writes `~/.config/gch/config.yaml`. Edits reload automatically; if a saved config is invalid, gch keeps the last good one and shows the error in the menu.

Every launch also copies `~/.config/gch/AGENTS.md` from the app bundle (source: `bundle/AGENTS.md`): a guide for coding agents customizing gch (config reference, item schema, CLI, examples). Run your agent in that folder (or tell it to read that file) and ask, e.g., "track my GitHub Actions runs". The file is overwritten when it changes, so keep your own notes elsewhere.

> Builds pass `--disable-sandbox` to SwiftPM because its sandbox breaks macro plugins when the build itself runs inside a sandbox. `@State` is avoided in the views for the same toolchain reason (the CLT don't ship the SwiftUI macro plugin).

## CLI

The app binary doubles as the CLI: launched by macOS it's the menu bar app, called with arguments it's a command-line client for the running app. It reads port/token from the config and starts the app in the background if it isn't running.

```sh
# Items: gch <cmd> <source> <id> [--title --subtitle --detail --state --progress --url --started --eta --ttl]
gch start backup nightly --title "Nightly backup"          # running, timer starts now
gch set   backup nightly --progress 6/10 --detail "6 of 10 volumes" --eta 4m
gch done  backup nightly                                    # succeeded (notifies)
gch fail  backup nightly --detail "disk full"               # failed (notifies)
gch rm    backup nightly                                    # or `gch rm backup` to clear the source

# Wrap any command: running → succeeded / failed / stopped by exit code.
# Output and exit code pass through; tracking never makes the command fail.
gch run -- make deploy
gch run --source ci --id deploy --title "Deploy prod" --keep 2h -- ./deploy.sh prod

# Scripts that already produce JSON
some-script | gch set mysource --stdin             # upsert items
some-script | gch set mysource --stdin --replace   # replace the source's items

gch ls [source] [--json]     # what the app shows
gch refresh [source]         # poll command/http sources now
gch status                   # is the app running?
gch app                      # run the app in the foreground (debugging)
gch --help, gch <cmd> --help
```

Value formats: `--progress 0.4 | 40% | 3/10 | none`, `--eta 10m | <ISO time>`, `--started now | <ISO time> | <epoch>`, `--ttl 30m`. States: `queued running waiting succeeded failed stopped` (aliases like `done`, `error` accepted).

## Item schema

Every source produces JSON in this shape (a bare array or a single item object is also accepted; empty output = no items):

```json
{
  "items": [
    {
      "id": "jr_abc123",
      "title": "etl-daily",
      "subtitle": "Glue · G.1X × 10",
      "state": "running",
      "progress": 0.42,
      "startedAt": "2026-12-01T09:12:00Z",
      "finishedAt": null,
      "eta": null,
      "url": "https://console.aws.amazon.com/...",
      "detail": "Stage 3/7",
      "ttl": 3600
    }
  ]
}
```

| field | notes |
|---|---|
| `id` | required, unique within the source |
| `title` | defaults to `id` |
| `state` | `queued` `running` `waiting` `succeeded` `failed` `stopped` `unknown`; case-insensitive, common aliases mapped (`STARTING`→queued, `TIMEOUT`/`ERROR`→failed, `done`→succeeded, `cancelled`→stopped, `idle`→waiting …) |
| `progress` | 0–1 (values > 1 read as percent); omit/null = indeterminate |
| `startedAt` `finishedAt` `eta` | ISO 8601 (any offset, any fraction digits) or epoch seconds/ms |
| `url` | opened on click / notification click |
| `ttl` | push only: seconds after last update before the item expires |

## Config

```yaml
hideFinishedAfter: 1h          # hide terminal items this long after they finish (omit = never)

notifications:
  enabled: true
  states: [succeeded, failed, waiting]

push:
  enabled: true
  host: 127.0.0.1
  port: 47800
  # token: secret              # require "Authorization: Bearer secret"

# shell: /bin/zsh              # shell for commands/transforms
# loginShell: false            # true = source your profile (slower)
# path: /opt/custom/bin        # extra PATH; Homebrew and ~/.local/bin are added automatically
# env: {AWS_REGION: us-east-1} # env for every command

sources:
  - id: glue-etl               # letters, digits, . _ -
    name: Glue · etl-daily     # display name (optional)
    type: command              # inferred from command/url if omitted
    command: aws glue get-job-runs --job-name etl-daily --max-results 5 --output json
    transform: jq -s -f ~/.config/gch/transforms/glue.jq
    interval: 30s              # 1s minimum; units ms s m h d
    timeout: 20s
    env: {AWS_PROFILE: prod}

  - id: builds
    url: http://localhost:8080/jobs
    method: GET
    headers:
      Authorization: Bearer ${env:BUILD_TOKEN}
    transform: jq '{items: [.jobs[] | {id, title: .name, state: .status, progress}]}'
    interval: 10s

  - id: claude                 # push source: only sets name and position
    name: Claude Code
    type: push
```

- `transform` is any shell command: raw output arrives on stdin, gch JSON must come out on stdout.
- On failure (non-zero exit, timeout, bad JSON, HTTP error) the source shows the error and keeps its last good items.
- `${env:NAME}` is expanded in `url`, `headers` and `body`; commands use normal shell `$NAME`.

## Inbox

A second tab for things that *arrive* rather than *progress*: tickets assigned to you, review requests, articles from your crawler. Sources stay plain CLIs; gch remembers what it has seen and owns read/unread.

```yaml
inbox:
  keepFor: 30d                 # entries leave the inbox this long after gch first saw them

sources:
  - id: reviews
    name: Review requests
    view: inbox                # show in the Inbox tab instead of Jobs
    command: gh search prs --review-requested=@me --state open --json number,title,url,updatedAt,repository
    transform: jq '[.[] | {id: .url, title, url, subtitle: .repository.nameWithOwner, date: .updatedAt}]'
    interval: 5m
    backfill: 100              # first sync: up to this many existing items show unread (newest first)
    onGone: auto               # source stopped listing an item: auto | keep | drop
    notify: true               # one notification per sync ("4 new in Review requests")

  - id: crawler                # pushed: gch set crawler <id> --title ... --url ...
    view: inbox
    type: push
```

- The source reports what exists *now* (a snapshot). Ids gch hasn't seen become unread entries.
- First sync shows up to `backfill` existing items unread; older ones are archived silently, so they never show up as new.
- `onGone`: `auto` keeps unread entries (dimmed) and removes read ones; `keep` keeps all until retention; `drop` removes at once.
- Inbox items use `id`, `title`, `subtitle`, `detail`, `url`, plus `date` (sort key, ISO 8601 or epoch) and `author`. `state`/`progress` are ignored.
- Click opens `url` and marks the entry read. Hover for read/unread and archive. Blue dot in the menu bar = unread.
- State lives in `~/Library/Application Support/gch/inbox.json`. Removing a source (or its `view: inbox`) forgets its entries.

```sh
gch inbox                      # unread entries
gch inbox ls --all [source]    # everything not archived
gch inbox read jira PROJ-12    # also: unread, archive
gch inbox read [source]        # mark a source (or everything) read
```

## HTTP API (what the CLI uses)

You normally don't need this: it's what `gch` talks to, documented for tools that can't run a binary (other machines via SSH tunnel, webhooks…). Bound to `127.0.0.1:47800` by default. Push sources need no config; unknown ones appear below configured sources. Pushed items survive restarts (`~/Library/Application Support/gch/push.json`).

| method & path | effect |
|---|---|
| `POST /v1/sources/{source}/items` | upsert: new ids created; existing ids merged field by field (missing field = keep, `null` = clear) |
| `PUT /v1/sources/{source}/items` | replace the source's items with exactly this snapshot |
| `POST /v1/items?source={source}` | same as the POST above (`source` defaults to `push`) |
| `DELETE /v1/sources/{source}/items/{id}` | remove one item |
| `DELETE /v1/sources/{source}` | remove all items of a push source |
| `GET /v1/items` | everything gch currently shows, all sources |
| `POST /v1/sources/{source}/refresh` | poll a command/http source now |
| `POST /v1/refresh` | poll all sources now |
| `GET /v1/inbox[?all=1&source=…]` | inbox entries (unread unless `all`) |
| `POST /v1/inbox/{source}/{id}/read` | mark read (`/unread`, `/archive` likewise) |
| `POST /v1/inbox/{source}/read`, `POST /v1/inbox/read` | mark a source / everything read |
| `GET /v1/health` | `{"ok":true}` |

Body: one item, an array, or `{"items": [...]}`. Max 1 MB, `Content-Length` required (curl does this).

```sh
# start
curl -s localhost:47800/v1/sources/backup/items -d '{"id":"nightly","title":"Nightly backup","state":"running","progress":0}'
# update progress only
curl -s localhost:47800/v1/sources/backup/items -d '{"id":"nightly","progress":0.6,"detail":"6/10 volumes"}'
# finish (notifies), auto-remove after an hour
curl -s localhost:47800/v1/sources/backup/items -d '{"id":"nightly","state":"succeeded","progress":null,"ttl":3600}'
```

## Recipes

### AWS Glue

`examples/transforms/glue.jq` (installed to `~/.config/gch/transforms/`) maps `get-job-runs` output. Glue has no progress percentage, so for RUNNING runs it estimates elapsed ÷ average duration of that job's recent successful runs (capped at 99%). Several jobs in one source:

```yaml
  - id: glue
    name: Glue
    command: for j in etl-daily etl-hourly; do aws glue get-job-runs --job-name "$j" --max-results 5 --output json; done
    transform: jq -s -f ~/.config/gch/transforms/glue.jq
    interval: 30s
    env: {AWS_PROFILE: prod}
```

All Glue jobs of a Step Functions state machine (job list read from the definition, cached 10 min; runs fetched in parallel). `make examples` installs the script:

```yaml
  - id: glue-pipeline
    name: Pipeline · prod
    command: ~/.config/gch/scripts/glue-sfn-runs.sh my-state-machine
    transform: jq -s -f ~/.config/gch/transforms/glue.jq
    interval: 60s
    timeout: 45s
    env: {AWS_PROFILE: default, AWS_REGION: us-east-1}
```

### Claude Code sessions

`gch hook claude` turns Claude Code hook events into items in the `claude` source: prompt submitted → running (timer per turn, detail = prompt / current tool), stop or permission prompt → waiting (notifies), session end → removed. Add to `~/.claude/settings.json`:

```json
{
  "hooks": {
    "SessionStart":     [{ "hooks": [{ "type": "command", "command": "gch hook claude" }] }],
    "UserPromptSubmit": [{ "hooks": [{ "type": "command", "command": "gch hook claude" }] }],
    "PreToolUse":       [{ "hooks": [{ "type": "command", "command": "gch hook claude" }] }],
    "Notification":     [{ "hooks": [{ "type": "command", "command": "gch hook claude" }] }],
    "Stop":             [{ "hooks": [{ "type": "command", "command": "gch hook claude" }] }],
    "SessionEnd":       [{ "hooks": [{ "type": "command", "command": "gch hook claude" }] }]
  }
}
```

It never blocks Claude: 1s timeout, always exits 0, and does nothing if the app isn't running. Use `--source NAME` to group differently.

### Long jobs in your own scripts

```sh
gch start etl load --title "Load warehouse"
for i in $(seq 1 10); do
  load_chunk "$i"
  gch set etl load --progress "$i/10" --detail "chunk $i"
done
gch done etl load --ttl 1h
```

## Layout

```
Sources/GchCore   schema, config, shell runner, fetcher, push state, HTTP parser (unit-tested)
Sources/GchCore   … also the CLI's API client and the Claude hook mapping
Sources/gch       menu bar app (status item, SwiftUI popover, store, push server, notifications) + CLI.swift
examples/         glue.jq transform
scripts/bundle.sh builds build/gch.app (ad-hoc signed, LSUIElement)
```
