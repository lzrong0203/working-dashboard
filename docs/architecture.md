# Architecture

## Concepts

| Term | Meaning |
|---|---|
| **realm** | A privacy boundary, such as `personal` or `work`. Each realm has exactly one **hub**, and its data is stored only there. |
| **profile** | One Claude Code config dir on one machine (`~/.claude`, `~/.claude-work`, …), mapped to a realm. |
| **agent** | One process per machine. It collects every profile on that machine and pushes each snapshot to the profile's realm hub. |
| **hub** | Stores a realm's sessions (SQLite) and work-item cards (Markdown), and serves its board on `127.0.0.1`. |
| **item** | A card: experiment, eval, code project, ops task or project. Cards are linked to sessions and to each other by typed edges. |

## Example topology

```
laptop      profiles: personal → hub on home-server     work → hub on work-mini
work-mini   profiles: personal → hub on home-server     work → local hub (:8741)
home-server profiles: personal → local hub (:8740)

browser on laptop:
  ssh -L 8740:127.0.0.1:8740 home-server
  ssh -L 8741:127.0.0.1:8741 work-mini
  open http://127.0.0.1:8740  → the page also connects to its configured peers (8741)
```

Work data never touches the personal hub, and the reverse is also true. The
browser merges the two realms at view time.

## Data flow

1. **Collect** (`wd/collect/claude.py`), every `interval_s` (default 10 s):
   - read `<profile>/sessions/*.json` and drop entries whose pid is dead;
   - keep only entries whose process provably runs with this profile's config
     dir: its `CLAUDE_CONFIG_DIR`, or `$HOME/.claude` when unset, read from the
     process's own environment (`/proc` on Linux, `KERN_PROCARGS2` on macOS).
     Profiles may share one registry through a symlinked `sessions/`, which is
     what lets sessions on different accounts message each other. An entry whose
     owner can't be read, or whose pid now belongs to a process started at
     another time than the entry records, is dropped rather than guessed;
   - for each live session, read new bytes appended to its transcript and keep
     only the newest `ai-title`, `last-prompt`, `away_summary` and `gitBranch`.
     The first read looks at the last 4 MB; later reads parse only what was
     appended.
2. **Redact** (`wd/snapshot.py`): clip lengths. Realms with `send = "minimal"`
   lose every content field.
3. **Push** (`wd/transport.py`): `ssh <hub> ~/.local/bin/wd rpc` with
   `{"op":"ingest","envelope":…}` on stdin.
   - A snapshot is sent only if it changed, plus a heartbeat every `heartbeat_s`.
   - A failed snapshot is dropped, because the next one supersedes it.
   - A failed item operation is spooled and replayed.
4. **Ingest** (`wd/hub/store.py`): a full-state upsert per (host, profile).
   Sessions missing from the snapshot become `gone`, and every status change is
   written to `events`.
5. **Serve** (`wd/hub/server.py`): a watcher thread checks `PRAGMA data_version`
   and the cards' mtime every second, and recomputes at least every 15 s
   (attention depends on elapsed time). Browsers get the state over SSE.
6. **Attention** (`wd/attention.py`): `(level, reason)` per session. It sets the
   sort order and the badges, and level 3 triggers one ntfy push per episode.

## Work items

Cards are stored at `<hub data_dir>/items/<id>.md`. If the data dir is a git
repo, every change is committed automatically, so history is free.

```yaml
---
id: exp-20261115-a1b2
type: experiment
title: v7 without long-term memory
slug: v7-nomem
status: done            # planned | running | done | failed | abandoned | superseded
verdict: supported      # supported | refuted | inconclusive | n/a  (separate from status)
edges:
  - {type: ablation_of, to: exp-20261101-9f3c, note: memory module disabled}
hypothesis: most of v7's gain comes from long-term memory
expected: accuracy drops > 5 points
conclusion: −8.3 points; memory is the main driver
launcher: ./run-v7-nomem.sh
sessions: [laptop/personal/1f2e…]
---
free-form notes

## Log
- 2026-11-15 14:02 [observation/agent] eval at 300 samples finished, acc 0.512
```

Edge types:

- *Lineage* (at most one per item, no cycles): `derived_from`, `ablation_of`,
  `variant_of`, `scaled_from`, `rerun_of`.
- *Context* (any number): `evaluates`, `supersedes` (marks the target
  `superseded`), `informed_by`, `part_of`.

The CLI talks to the hub only, so each realm's cards have a single writer and
never produce merge conflicts.

## Research records (研究 view)

Some projects already keep one file per pre-registered experiment: hypothesis,
pass/lose criteria, who decides, verdict. wd reads those files where they are
and never copies them.

```toml
# hub config (private)
[[hub.research]]
name  = "proj"                      # lowercase key
label = "Adsorption study"          # shown on the board
path  = "~/projects/proj/registry"  # one JSON object per file
# fields.why = ["motivation"]       # optional: map differently named fields
```

- **Normalising.** The hub reads each record's id, date, title, family code (for
  example `ABL-2c` → `ABL`), status and verdict, then folds them into one
  outcome: pass, fail, inconclusive, void, running or open.
- **Links written in the records.** These come from structured fields only:
  `parent` → *follows*, REG ids in `why` → *because*, re-adjudications,
  `superseded_by`, and "取代 / 更正 REG-…" phrases.
- **Mentions.** Every other id a record mentions is kept as a weak *mentions*
  link. In practice most mentions mean "uses this constant or rule", so drawing
  them as edges turns the map into one big tangle. The 被引用 mode uses them
  instead, to show what many conclusions lean on.
- **Overlay.** `<data_dir>/research/<name>.json` holds what the records don't
  say:
  - the question each record serves, and short why / result lines;
  - typed links found in the prose (*because*, *follows*, *uses*, …), each
    carrying the quote it rests on and `by: "ai"` until a person confirms it.

  When the overlay has questions, the view groups records by question instead
  of by family code.
- **Cost.** The board's state carries only a fingerprint per source. Browsers
  fetch `/api/research?name=…` when that fingerprint changes.

### Projects that never pre-registered

Many projects only have write-ups: an experiment log in Markdown, commit
messages. `wd research reconstruct` turns those into records the same pipeline
can use:

```toml
[[hub.research]]
name   = "deploy"
label  = "Deployment trials"
path   = "~/wd-data/research/deploy-records"   # written by reconstruct, not by the project
format = "reconstructed"
ladder = ["idea only", "offline benchmark", "nightly A/B on staging", "user comparison", "confirmed in production"]
unit   = "questions"   # what a record's n counts
min_n  = 20            # below this n a result is "preliminary"
```

```bash
wd research reconstruct deploy --doc ~/projects/app/docs/trial-log.md --git ~/projects/app
wd research propose deploy --model sonnet --synth-model opus
```

- Claude reads one section at a time and proposes one record per round: why,
  what changed, how it was compared, the result, the effect (better / no
  difference / worse / mixed / unclear / running) and what was decided.
- Every field must quote its section. A field whose quote isn't there is
  dropped, and the record lists what was removed. The effect needs a verified
  result; the sample size must be a number in the text. The date must appear in
  the section or in a quoted commit subject; otherwise the first commit naming
  the round's code is used.
- Records get `REC-` ids that stay the same across reruns, and the board shows
  "有改善 / 沒改善 / 看不出來" instead of pass/fail, because there was no
  threshold set in advance.
- `ladder` (five steps, weakest first) also works for pre-registered projects.
  It drives the evidence-ladder column and the confidence wording that the
  propose stage computes.

### Decisions in the meeting report

A meeting report must not list an item as "needs a decision" when the records
already settled it. So the report stage is given each record's own words on
what was decided or comes next, not just AI summaries: a status with words in it
(for example "frozen by the user"), `adopt` / `decision` fields, and
`next_step` fields, read at the top level and inside `result`. Map other names
with `fields.decision` / `fields.next`.

Every item in "needs a decision" and in "already settled" must quote a record:

- for a decision, a quote showing it is still open;
- for a settled item, a quote showing it was decided.

The generator checks each quote against the record. An item without a verified
quote stays in the report with a warning to check it before the meeting.
Decisions that never reached any record still need a person to add them.

### Pull requests

Projects often keep their process on GitHub. With `repo` set, the hub links each
record to the pull requests that changed it:

```toml
[[hub.research]]
name = "proj"
path = "~/projects/proj/registry"
repo = "owner/name"   # private config only
```

- **Reading only.** The hub machine's own `gh` login lists every PR with the
  files it changed. It writes `<name>.github.json` beside the overlay, refreshes
  hourly in the background while the page is open, and keeps the last good list
  if a refresh fails. `wd research github <name>` refreshes on demand and prints
  how many records got links. Nothing is written to GitHub.
- **Links come from changed files, not prose.**
  - *登記 / 補記*: the PR changed the record's own file (`<dir>/<file>` must
    match). The first merged PR added it; later ones appended to it.
  - *待合併*: an open PR changes the record's file.
  - *內文寫到*: the record itself names the PR ("PR #12", ".../pull/12").
  - A PR that changes more than five record files is marked 整批.
  - A PR that merely mentions a record id is not linked, for the same reason
    mentions aren't edges.
- **Reconstructed records** don't live in the repo. They only get weak
  *可能相關* links: the record's line name appears in the PR title or branch,
  and the PR merged between 3 days before and 14 days after the record.
- **Where the links show.**
  - Each record card shows up to three chips; the rest fold away.
  - The report appendix gets a PR column.
  - The Markdown export carries PR numbers, never URLs.
  - Report prose never cites PRs, and PR text never feeds the claims or report
    stages: agent-written PR descriptions would otherwise "verify" claims
    against themselves.

### Confirmed items (人已確認)

Each run of the report stage words things a little differently, so a reviewed
report can't simply be regenerated. Items a person has checked live in their own
file, `<name>.decisions.json` beside the overlay. The generator reads it and
never writes it.

- In the report view, every generated decision or settled item has buttons:
  - **確認**: opens a form prefilled with the item, to save as-is or reworded.
  - **其實已經定了 / 其實還沒定**: moves the item to the other section.
  - **不對**: dismisses it.
- **新增** adds an item no record mentions, such as a manager decision that was
  never written down. **修改** edits an entry, for example to record the
  outcome once a decision is made. **取消確認** removes an entry and needs a
  second press.
- Confirmed entries come first in their section, marked 人已確認 with a date.
  Dismissed ones are listed folded, with 復原.
- **Matching.** A generated item counts as an already-checked one when its text
  equals the wording the person confirmed or dismissed, or is close to either
  wording (`same_item`: character overlap ≥ 0.6, at least four characters).
  This matching runs both when the page loads and when a new report is
  generated. The report prompt also lists what was confirmed or dismissed, so
  later runs neither repeat nor revive those items.
- **Markdown export.** It marks each item 人已確認 or AI 草稿，未確認.

## Security properties

- Session data and work items are written only through `ssh <hub> wd rpc`, so
  access control for them is your SSH keys.
- One HTTP write exists: `POST /api/research/decisions`, a person confirming or
  dismissing report items. It is accepted only when all of these hold:
  - the `Origin` is a board page: loopback, on this hub's port, a peer hub's
    port or a realm's view port (other local pages, such as dev servers or the
    pixel office, are refused);
  - the request carries `X-WD-Write: 1` and a JSON content type, so a
    cross-site form can't send it and a browser must pass a CORS preflight;
  - the body is at most 32 KB, and every field is clipped and validated.

  It writes only `<name>.decisions.json`, atomically and under a lock.
- The server binds `127.0.0.1` and rejects any non-loopback `Host` or `Origin`,
  which blocks DNS rebinding. CORS is allowed only between loopback origins, for
  the realm merge.
- A hub refuses requests addressed to a different realm.
- The board stays read-only for sessions: nothing on a hub can start or steer a
  Claude session. Starting and talking to work is local: the macOS app
  (`macos/`) runs `claude` as the logged-in user, either as a background
  session (`claude --bg`) or as an in-app conversation in stream-json mode
  (`--permission-prompt-tool stdio`, so permission requests come back to the
  app as `can_use_tool` control requests). It reads `wd sessions --watch` (this
  machine's sessions, no hub involved), opens no port, passes prompts as
  argument arrays or JSON on stdin, and never types into terminal sessions.
- Hub processes are meant to run at low priority with hard caps; see
  `deploy/systemd/wd-hub.service` (`Nice=19`, `CPUQuota`, `MemoryMax`,
  `IOSchedulingClass=idle`).

## Front end

- **Views and looks are separate.**
  - A *view* is a tab (Sessions, 實驗與工作).
  - A *look* is a visual world applied to the whole page: desk, studio, flap or
    kanban, set by `<html data-look>` before first paint.
  - Every look redefines all colour tokens and commits to a single colour
    scheme.
  - The data and the markup contract don't change between looks.
- **Loading.** `web/core.js` holds the shared state and imports nothing; views
  import it, and never `app.js`. `tests/web_smoke.mjs` loads the real modules
  under a DOM stub and renders every look.
- **Rendering.** Renders are coalesced with `setTimeout`, not
  `requestAnimationFrame`, which never fires without a display link.
- **Status strip.** The hub ships each session's last 12 h of transitions
  (`history`). The strip draws segments with a 2 px surface gap, gives each
  segment a hover title, and carries an `aria-label` with the same facts.

## Robustness

- **Card writes are serialised.** Every item operation runs under an exclusive
  `flock` on the data dir. Each card is validated *together with* the other
  cards it modifies (for example, the target of a `supersedes` edge) before
  anything is written. Files are replaced atomically.
- **Retries are safe.** Item requests carry a request id (`rid`). The hub stores
  each response and returns it again for a replay, so a lost reply never applies
  a request twice. Spooled requests replay in submission order, and new requests
  queue behind any backlog.
- **One bad card can't stop the board.** Malformed or duplicate cards are
  skipped and listed on the board. Every SQLite write runs in a transaction that
  rolls back on error.
- **The hub host is protected.** `wd serve` and every ssh-spawned `wd rpc`
  lower their own priority (SCHED_IDLE, nice 19, idle I/O on Linux), so the
  protection doesn't depend on the service manager. Sockets have timeouts, event
  streams are capped, and ntfy delivery runs on its own thread. A session is
  marked notified only after ntfy accepted the push.
- **Realms can't leak.** A hub checks that every session in a snapshot carries
  the snapshot's realm, host and profile. An unmapped `CLAUDE_CONFIG_DIR` is an
  error, never a guess. A session belongs to the profile its process was started
  with, even when several profiles share one `sessions/` registry; a profile that
  isn't in the config isn't reported at all.

## Roadmap

- **M1** (done): session board, item cards, `wd exp` / `wd item` CLI, the
  `experiment-log` skill, ntfy alerts.
- **M2**:
  - a lineage graph per experiment family, with a compare table;
  - backfill from existing launcher scripts: naming rules propose edges, and a
    human confirms them.
- **M3**:
  - views per work type (a code-project timeline, an ops checklist);
  - links to machine health;
  - a mobile digest page;
  - Codex sessions;
  - a Claude Code mod showing "N sessions waiting".
