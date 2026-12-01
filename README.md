# UT99 ServerLog Analyzer

Automatically downloads the FMJ UT99 server's session logs (`/System/server-old.log` and the live
`/System/server.log`) via WinSCP,
analyzes the newest for issues, anomalies, and problems using the Anthropic API, and writes a clean,
professional **Obsidian-flavored markdown report** — with severity-ranked findings, root
causes, and proposed solutions.

Built to run unattended on a daily schedule, or on demand from a PowerShell prompt. Modeled on
the sibling **UT99 ChatLog Analyzer** (same WinSCP saved-session + Anthropic API patterns).

---

## What it produces

Each run writes to `D:\Dropbox\Gaming\UTLogs\ServerLogs`:

- `Raw Server Logs\server.yyyymmdd_hhmm.log` — one archive per server session, named from the
  log's own "Log file open" time (kept separate from the reports below). Both the previous and
  the live session log are fetched every run, so a run can archive more than one. A longer
  capture of a session that is still running supersedes the shorter one already archived. This
  folder is a **permanent archive** — nothing deletes from it.
- `FMJ Server Log Analysis <date>.md` — the report. One report per **day**: every archived
  session that opened on that date is merged into it, so a day with several restarts still
  produces a single report.

The report contains:

- **YAML frontmatter** (status, engine, date, first/last log entry, tags) for Obsidian. The
  coverage window's endpoints live here — `log_first_entry` / `log_last_entry` — and only the
  elapsed span is repeated in the dashboard.
- **Executive summary** and an overall status callout (Healthy / Minor Issues / Needs Attention / Critical).
- **Sessions** — one row per server session merged into the report (opened, last entry, length,
  players, maps, hard errors, warnings, script warnings). Omitted when the day held one session.
- **Shutdowns** — what ended before each server start in the report: when the server was down by,
  its last log activity, and the reason if one was logged. A shutdown caused from outside (NFO
  restart or control panel) logs no reason, so those rows read "No reason logged".
- **Health Dashboard** with day-over-day deltas, opening with a `Log covers` span row. Deltas are
  against the most recent **earlier** report, so re-running an old day still compares backwards.
- **Changes Since Last Run** — brand-new and resolved issue signatures.
- **Findings** — severity-ranked (`Critical`/`High`/`Medium`/`Low`), each with evidence,
  root cause, and a proposed solution, using Obsidian callouts. Two config lists drop findings
  from this section (and this section only — they can still surface in Recommendations):
  `SuppressedFindingsMaps` for chronic, already-known map-authoring issues, and
  `SuppressedFindingsPatterns` for whole topics, currently client-side skins.
- **Players & Connections** — per-player connects, session times, peak concurrent players, churn detection.
- **Issues by Map** — warnings/script-warnings/errors attributed to the map that caused them.
- **Anti-Cheat / Integrity** and the recurring-signature tables. `Failed to load` signatures are
  deliberately absent from Recurring Warnings — they belong to Failed-to-Load Offenders below,
  which shows the same events with real names instead of `<x>` placeholders; a pointer line says
  how many were moved.
- **IG+ Net & Detection Summary** — one row per player built from IG+'s per-map
  `[JITTER-SUMMARY]`/`[DET-SUMMARY]` lines, summed across the day: moves, lateness, % within 2
  ticks, longest gap, gaps over 100 ms, lost moves, ping, and outlier **Flags**. The raw lines are
  never reproduced, and the API gets one line naming the flagged players only. These are IG+
  netcode diagnostics, not anti-cheat output, so flags are leads, not verdicts. The ones worth a
  closer look are `gaps>100ms low-loss` (moves arriving late in clumps but not lost, as a lag
  switch would cause), `eyeRefused` (the client's eye height was more than 24 units from the
  server's) and other `DET` counters (client/server prediction disagreements). Thresholds: `NetStatFlags`.
  IG+'s Adaptive Buffering queue fields are not used, because they become routine for any
  laggy player once `bEnableAdaptiveBuffering` is switched on.
- **Failed-to-Load Offenders** — every distinct `Failed to load "…"` message with its real
  package/object name kept verbatim (not bucketed to `<x>`) and an occurrence count, all
  offenders listed (uncapped). Surfaces exactly which packages/files the server is missing.
- **Recommendations** checklist and a collapsible raw-tally appendix.

Every table is written column-aligned in the raw markdown — cells padded to a per-column width —
so the `.md` reads as a table in a plain-text view, not only through a renderer.

---

## How it works

1. **Fetch** — WinSCP (`WinSCP.com`) opens the saved session and downloads **both** session logs:
   `/System/server-old.log` (the previous, closed session — UT99 rotates `server.log` here at every
   restart, but it is **not reliably present**, so a failed fetch is only a warning) and
   `/System/server.log` (the live session, which exists whenever the server is running and is
   therefore the dependable source). Each copy is archived in `Raw Server Logs\` as
   `server.yyyymmdd_hhmm.log`, named from the log's own "Log file open" time. Archiving both means
   a session is never lost even when it isn't the one reported.

   **What gets reported** is then chosen from the archive, not from the download: every session
   that opened on the report date (default: yesterday, or `-Date`) is merged into one report, so a
   day with several restarts produces a single report with a **Sessions** row per session rather
   than one report per restart.

   If an archive for that session already exists, a **longer** fetched copy supersedes it (a
   growing capture of the same appended log is a strict superset); otherwise the existing archive
   is kept. `Raw Server Logs\` remains a permanent, never-wiped archive.

   Before the API call, a **duplicate-run guard** compares the session's "Log file open" time and
   line count against `last-run.json`; if both are unchanged the run exits 0 without analyzing or
   rewriting the report. `-Force` overrides it.
   > **Why both logs (2026-10-31):** `/System/server-old.log` was absent despite a 03:05 restart
   > that should have created it, and that session was lost for good. The old `/Logs/` fallback
   > then resolved the "fetched" file as the newest file already in `Raw Server Logs\`, so roughly
   > half the daily runs re-analyzed the previous session and rewrote an identical report at full
   > API cost. The `/Logs/` source has produced nothing since 2026-10-01 and has been removed.
   > Note also that FTP directory listings on this host return **stale sizes and mtimes**, so
   > existence is probed only by attempting the download — never by a listing.
2. **Digest** — a deterministic regex pre-scan deduplicates issue lines into *signatures with
   counts* (top-N per bucket), plus a tag histogram, per-map attribution, and connection/player
   analytics. Only this bounded digest — never the raw log — is sent to the API, so token cost
   stays flat regardless of log size.
3. **Analyze** — the digest goes to Claude (`claude-sonnet-4-6`) for interpretation, severity
   rating, root causes, and solutions.
4. **Report** — results render to Obsidian markdown; trend history is saved for next time.

---

## Requirements

- **Windows** with **PowerShell 7** (`pwsh.exe`).
- **WinSCP 6.5+** with a saved session named `FMJ FTP Server` (shared with the ChatLog Analyzer).
- **`UT99_ANALYZER_API_KEY`** as a User environment variable (set by `Setup.ps1`). Deliberately not `ANTHROPIC_API_KEY`, which Claude Code would use in preference to a Pro subscription login.

---

## First-time setup

```powershell
cd "D:\Dropbox\Computing1\BatchFiles_Scripts\Claude Projects\UT99\UT99 ServerLog Analyzer\_system\Bin"
.\Setup.ps1
```

`Setup.ps1` creates folders, verifies WinSCP and the saved session, stores the API key, and
smoke-tests the API. (Optional if you already run the ChatLog Analyzer — the key and session
are shared.)

---

## Usage

```powershell
# Full run: download both session logs, archive them, analyze the newest, write report.
.\"UT99 ServerLog Analyzer.ps1"

# Archive only: save the fetched logs to the raw archive and exit (no analysis, no report).
# This is what the hourly scheduled task runs; costs nothing but bandwidth.
.\"UT99 ServerLog Analyzer.ps1" -ArchiveOnly

# Report a specific day: every archived session that opened on it is merged into one report.
.\"UT99 ServerLog Analyzer.ps1" -NoFetch -Date 2026-11-08

# Re-analyze even when nothing has changed since the last run (bypasses the duplicate-run guard).
.\"UT99 ServerLog Analyzer.ps1" -Force

# Offline parse test (no download, no API cost).
.\"UT99 ServerLog Analyzer.ps1" -NoFetch -NoAnalysis -LogFile "D:\Dropbox\Gaming\UTLogs\ServerLogs\Raw Server Logs\server.20260802_0330.log"

# Re-analyze a specific local log without touching the server.
.\"UT99 ServerLog Analyzer.ps1" -NoFetch -LogFile "<path to a .log>"
```

| Switch | Effect |
|---|---|
| `-ArchiveOnly` | Download and archive the session logs, then exit (no digest, API call or report). |
| `-NoFetch` | Skip the server download (use with `-LogFile`). |
| `-NoAnalysis` | Skip the Claude API call (deterministic tallies only, no cost). |
| `-LogFile <path>` | Analyze a specific local log. Also bypasses the duplicate-run guard. |
| `-Force` | Analyze even when the session and line count are unchanged since the last run. |
| `-Date <yyyy-MM-dd>` | The day to report: every archived session that opened on it is merged into one report (default: yesterday). With `-LogFile` it only labels the report. |

> **Caution:** `-NoAnalysis` writes a real report file (just without the AI narrative) — if a
> log's session date already has a real analyzed report, running `-NoAnalysis` against it
> **overwrites that report with a no-analysis stub**. For smoke-testing changes, point
> `-LogFile` at a log whose date you don't mind clobbering, or re-run without `-NoAnalysis`
> afterward to restore it.

---

## Scheduling

```powershell
# Register BOTH tasks (requires an ELEVATED / Run-as-Administrator PowerShell).
.\Register-DailyTask.ps1

# Remove them.
.\Register-DailyTask.ps1 -Unregister
```

Both tasks use **local-time** triggers (not pinned to UTC), so they do not shift an hour at daylight-saving changes.

Two tasks do the work:

| Task | When | What |
|---|---|---|
| `UT99 ServerLog Analyzer - Daily` | daily at **01:30** | Full run: fetch, merge the previous day's sessions, analyze, write the report. |
| `UT99 ServerLog Analyzer - Hourly Archive` | every hour at **:15** | `-ArchiveOnly`: fetch and archive both session logs. No digest, no API call, no report. |

The hourly task is what makes a session impossible to lose. The live `server.log` is buffered
server-side and `/System/server-old.log` is only *sometimes* created at a restart, so an hourly
capture is the only thing that guarantees a session which never rotates is still archived. Because
the daily run then merges whole days out of that archive, **it no longer has to be timed against a
restart** — which is why 01:30 replaced the old 07:30 slot chosen to follow NFO's ~07:00 restart.

Both are registered to **run whether you are logged on or not**, with **highest privileges**
(S4U + RunLevel Highest) — which is why registration needs an elevated shell.

> **Keep the daily run and its retries off 05:00.** A separate "Daily Restart" task force-reboots
> the machine (`shutdown /r /f`) at 05:00 every 3 days and will kill a run mid-fetch. 01:30 and its
> 30-minute retry grid clear that.

If the daily run fails (server unreachable, no network, WinSCP login failure), Windows Task
Scheduler **retries every 30 minutes** (count set by `-RetryCount`) until it succeeds, implemented
via restart-on-failure: the script exits non-zero on any fatal fetch failure. The hourly task has
no retry — the next hour is the retry. A daily run whose session and line count are both unchanged
since the last run exits 0 before the API call (see the duplicate-run guard), so a quiet day costs
nothing.

Adjust with `-Time`, `-HourlyMinute`, `-RetryIntervalMinutes`, `-RetryCount`, or register only the
daily task with `-NoHourly`.

---

## Configuration

All settings live in `_system\config.ps1`. Key values:

| Setting | Default | Purpose |
|---|---|---|
| `WinSCPSessionName` | `FMJ FTP Server` | Saved WinSCP session name |
| `RemoteLogPath` | `/System/server-old.log` | UT99's previous-session log (overwritten at every restart, and often absent — a failed fetch is only a warning) |
| `RemoteLivePath` | `/System/server.log` | The live session log; exists whenever the server runs, so this is the dependable source |
| `LocalLogFolder` | `…\UTLogs\ServerLogs` | Where the report is written (and the parent of `RawLogSubfolder`) |
| `RawLogSubfolder` | `Raw Server Logs` | Subfolder (under `LocalLogFolder`) where raw logs are archived, kept separate from reports |
| `ApiModel` | `claude-sonnet-4-6` | Anthropic model |
| `MaxSignaturesPerBucket` | `25` | Caps digest size (token control) |
| `NetStatFlags` | see `config.ps1` | Outlier thresholds for the IG+ Net & Detection Summary (timing, late, freeze, gaps, DET counters with per-counter minimums in `DetCounterMin`) |
| `SuppressedFindingsMaps` | `CyberSpace`, `Temple[0O]fThe[wW]inds`, `CodexEvolved`, `AncientPhobos`, `DarkFortress` | Case-insensitive regex fragments; findings mentioning these maps are dropped from **Findings** (still shown in **Recommendations**) |

---

## Guide: IG+ `[JITTER-SUMMARY]` and `[DET-SUMMARY]`

The FMJ server's IG+ build (`InstaGibPlus_next-netcode-6fb37fce`) writes two summary lines per
player at the end of each map. This guide explains what they measure, how the analyzer turns them
into the **IG+ Net & Detection Summary** table, and how to use them.

The field meanings below come from the IG+ source code for that exact build, not from guesswork.
See [Sources](#sources).

> [!IMPORTANT]
> **Both lines are netcode diagnostics, not anti-cheat output.**
> - JITTER was written to tune IG+'s *Adaptive Buffering* feature.
> - DET counts how often IG+'s client-side predictions disagreed with the server.
>
> Neither one kicks, bans or proves anything. Treat a flag as a reason to look closer, never as a
> verdict.

### Example lines

```
IGPlus: [JITTER-SUMMARY] lip moves=358588 lateMsAvg=6.8 lateMsMax=28 lateTicksAvg=0.7 lateTicksMax=2.8 under1Tick=82.6% under2Ticks=100.0% over50ms=0.0% slackMs=23.5 overSlack=11 overSlackEvents=11 gapMsMax=30 gaps50=0 gaps100=0 lostMoves=6 longMoves=0 tickMs=10.0 queuedMoves=0 queuedSec=0.0 queueEntries=0 stalls=0 delayMsMax=0 overCapMs=0 ping=24 at=19:37:45
IGPlus: [DET-SUMMARY] lip throws=0 translocates=0 landedApart=0 absorbed=0 throwApart=0 rejects=0 late=0 jumpDropped=0 lateSpot=0 shotRefused=0 shotUnbound=0 switchMismatch=0 clockHolds=0 hitShots=0 hitNoData=1 hitBoth=0 hitClientOnly=0 hitServerOnly=0 hitHeadDiff=0 hitDrawnDiff=0 hitDrawnRight=0 deadShots=0 deadShotHits=0 fireShared=0 fireMoved=0 eyeUsed=1 eyeRefused=0 eyeDiffAvg=0.015032 eyeDiffMax=0.015032 originFar=0 originGapMax=0.000000 ping=22 lostMoves=0 at=19:17:33
```

- `at=` is the server's clock time when the line was written, so you can match it to a player's
  report ("around 21:15") or to a demo.
- The last line of a log can be cut off mid-way, because the server writes its log in 16 KB
  blocks. The analyzer ignores any summary line that lacks its closing `at=` field.

### How often they are written

**At most once per player per map**, as the IG+ source for this build confirms
(`UTPure.Tick` and `bbPlayer.Destroyed` call `IGPlus_DetLogSummary`).

**When**
- **At the end of the match.** As soon as the game ends, IG+ goes through every player and writes
  their summaries. That's why all players on a map share the same `at=` time.
- **When a player leaves early.** A player who disconnects mid-map gets a summary right then,
  covering the part of the map they played.

**How often**
- **At most once per connection.** A player's summary is written once and then marked as done.
- Every map change starts a new connection in UT99, so the counters start from zero each map.
- A short reconnect gets its own, small summary. For example, on 2026-11-29 lip had a line with
  only 257 moves at 19:56:26.

**Pairing**
- The DET routine writes the JITTER line first, so the two normally appear together.
- **JITTER is skipped** when the player sent no moves on that map.
- **DET is skipped** when all of the player's counters are 0. On FMJ, `hitNoData` and `eyeUsed`
  count every sniper shot, so a player who never fired the sniper gets a JITTER line and no DET
  line.

**Gaps**
- If the server is killed mid-map (an NFO restart, a crash), nobody gets a summary for that map.

**Typical volume.** lip played all evening on 2026-11-29 and got 8 JITTER lines. The whole day's
log had 45 JITTER and 14 DET lines.

### `[JITTER-SUMMARY]`: how a player's moves arrive

A UT99 client sends a stream of "moves" (input plus position) to the server, roughly 300 a second
on today's clients. JITTER measures how evenly those moves arrive.

| Field | Meaning |
|---|---|
| `moves` | Moves received on this map |
| `lateMsAvg` / `lateMsMax` | How far behind the client's own clock each move arrived, in ms. The baseline is the player's **best** (lowest) arrival offset over the last 3–4 seconds. This measures **jitter** (variation), not ping: a steady 150-ping player can read 5 ms |
| `lateTicksAvg` / `lateTicksMax` | The same lateness in server ticks (`lateMs` ÷ `tickMs`) |
| `under1Tick` / `under2Ticks` | Share of moves arriving less than 1 or 2 ticks late. Higher is steadier. Healthy connections read about 80–98% and 100% |
| `over50ms` | Share of moves more than 50 ms late |
| `slackMs` | The lateness that would put this player into the Adaptive Buffering queue (average). It is set per player from their move rate and the server tick |
| `overSlack` / `overSlackEvents` | Moves later than that slack, and how many separate episodes they formed (a late move with none in the 3 seconds before starts a new episode). **Counted even while Adaptive Buffering is off** |
| `gapMsMax` / `gaps50` / `gaps100` | Server time between two consecutive arrivals: the longest, and how many exceeded 50 ms and 100 ms. A long gap means nothing arrived for that long |
| `lostMoves` | Moves that never arrived (holes in the timestamp sequence) |
| `longMoves` | Moves that each covered more than 50 ms of play: a **hitch on the client** (frame stall), not a network problem |
| `tickMs` | The server's average tick length. 10.0 means 100 Hz. Higher means the server was under load |
| `queuedMoves`, `queuedSec`, `queueEntries`, `stalls`, `delayMsMax`, `overCapMs` | Adaptive Buffering queue activity: moves that waited, time spent queued, times queued, times the clock stood still, the highest delay, and time above `AdaptiveBufferingMax`. **Always 0 while `bEnableAdaptiveBuffering=False`** (FMJ's current setting) |
| `ping` | The player's scoreboard ping when the line was written |

**Background: what Adaptive Buffering is for.** Without it, the server runs every move the moment
it arrives. A player whose packets arrive late and in clumps stands still on the server, then
covers the missed time in a single tick. Everyone else sees a stop followed by a jump, and that
player is hard to hit. With `bEnableAdaptiveBuffering=True`, IG+ queues that player's moves and
plays them back at the pace they were made. The player gets a little extra delay, up to
`AdaptiveBufferingMax` (default 100 ms), and everyone else sees smooth movement. Players with good
connections are never queued. The JITTER line exists to measure how often this would happen.

### `[DET-SUMMARY]`: client and server disagreements

IG+'s *deterministic netcode* lets the client predict some actions (translocator, weapon fire,
hit feedback) and checks each one against the server. DET counts the disagreements. The server's
result always wins.

| Group | Fields | Meaning |
|---|---|---|
| Translocator | `throws`, `translocates` | Disc throws and teleports |
| | `landedApart` / `absorbed` | Landings more than 8 units apart on client and server: corrected so the player saw it, or absorbed by the 16-unit bubble so nobody saw it |
| | `throwApart`, `rejects`, `late`, `lateSpot`, `jumpDropped` | Throws that started apart, rejected actions, actions that came through a resend or were held back, late throws from the thrower's own spot, and jumps at a landing that only the server took (dropped) |
| Weapons | `shotRefused` | The client showed a shot that the server did not fire, because the fire window was closed |
| | `shotUnbound` | The client showed a shot while the server held a different weapon |
| | `switchMismatch` | A weapon switch that the client and server resolved differently |
| | `clockHolds` | Seconds in which shots were held back by the fire-clock margin |
| | `fireShared` / `fireMoved` | Shots that waited in the same tick as another player's shot, and the ones among them that ran somewhere other than where they arrived |
| Hit feedback | `hitShots` | Shots that carried the client's own hit result |
| | `hitBoth` / `hitClientOnly` / `hitServerOnly` | Both traces hit; only the client's hit (it played a hit sound for nothing); only the server's hit (the sound came a ping late) |
| | `hitHeadDiff` | Head/body disagreements |
| | `hitDrawnDiff` / `hitDrawnRight` | Shots where tracing against the bodies as the client's screen drew them gave a different answer, and how many of those matched the server |
| | `hitNoData` | Rifle and sniper shots that reached the server with no client hit result |
| | `deadShots` / `deadShotHits` | "Shots from the dead": the shooter was killed by an earlier shot in the same server tick (with trades off), and how many of those the client had counted as a hit |
| Eye height | `eyeUsed` / `eyeRefused` | Each shot carries the client's eye height. The server accepts it only within **24 units** of its own value; `eyeRefused` counts shots where it was further off, and the server used its own instead. The IG+ source describes 24 units as "more than shake and smoothing make, little for a client that lies" |
| | `eyeDiffAvg` / `eyeDiffMax` | Average and largest difference, in units |
| Shot origin | `originFar` / `originGapMax` | Rifle and sniper shots fired while the shooter's position on the client and server were further apart than normal, and the largest gap |
| | `ping`, `lostMoves` | As in JITTER |

### What is normal on FMJ

These facts are specific to FMJ's setup (all-weapons Deathmatch, this IG+ build, its
`InstaGibPlus.ini`). Without them the data is easy to misread.

- **`hitShots=0` and `hitNoData` > 0 for everyone is by design, not a fault.**
  - Only the instagib rifle (`ST_SuperShockRifle`) and the NextSA sniper (`SA_SniperRifle`) send
    the client's own hit result.
  - FMJ's sniper is the standard `ST_SniperRifle`, which has that feature hard-coded off: it needs
    the sniper to be the only weapon carried.
  - So `hitNoData` is simply each player's **sniper shot count**. `eyeUsed` tracks it closely,
    because the eye height is still sent with every shot.
  - `hitBoth`, `hitClientOnly`, `hitServerOnly`, `hitHeadDiff` and `hitDrawnDiff` will **always
    be 0** on FMJ.
  - No setting changes this. `HitFeedbackMode=HFM_VisibleOnly` is a different feature (server hit
    sounds only when the victim is visible).
- **Translocator counters are all 0.** `bEnableDeterministicTranslocator=True` is set, but nobody
  uses the translocator on FMJ.
- **The queue fields are always 0**, because `bEnableAdaptiveBuffering=False`.
- **No jitter smoothing is active.** `JitterBoundingMode=JB_None` and Adaptive Buffering is off,
  so nothing evens out players whose moves arrive in clumps.
- **Typical ranges from 10 days of logs (Nov 2026):**

  | Field | Typical value |
  |---|---|
  | `lateMsAvg` | about 7 ms (90th percentile 12) |
  | `under2Ticks` | 100% for most players |
  | `gaps100` | 0 for most players |
  | `lostMoves` | a handful per map |
  | `eyeDiffMax` | 1–17 (largest seen 20.5) |
  | `eyeRefused` | non-zero only 4 times |
  | `tickMs` | 10.0, peaking at 13.4 |

### How the analyzer uses them

- **Aggregation.** `Add-NetStat` and `Get-NetStatSummary` add up each player's lines for the day:
  counts are summed, maximums take the highest value, and averages are weighted by moves.
- **Report.** The **IG+ Net & Detection Summary** table has one row per player, flagged players
  first. Columns: Maps, Moves, Late avg / max ms, ≤2 ticks, Max gap ms, Gaps >100ms, Lost, Ping,
  Flags. The raw lines are never copied into the report.
- **AI.** The model gets a single line listing only the flagged players. It is told to raise a
  finding only for manipulation-type flags (at most Medium), and to treat everything else as
  connection quality.
- **Flags and thresholds** (`Config.NetStatFlags`). The JITTER-based flags need at least
  `MinMoves` (2000) moves.

  | Flag | Raised when | Usually means |
  |---|---|---|
  | `timing X% ≤2 ticks` | `under2Ticks` < 97% | Unsteady connection (Wi-Fi, a congested route) |
  | `late max Nms` | any move > 250 ms late | A brief network spike |
  | `freeze Nms` | a gap ≥ 1000 ms | The client or connection froze for a second or more |
  | `gaps>100ms ×N` | 10 or more gaps over 100 ms in a day | A choppy connection |
  | `gaps>100ms ×N low-loss` | the above, with lost moves < 0.05% of moves | **Moves held back and released in clumps, not lost: the lag-switch pattern.** Also possible with some routers or ISPs that buffer |
  | `DET <counter>=N` | any counter in `DetCounters` ≥ its minimum (`eyeRefused` needs 2 in a day; the others 1) | A rare client/server disagreement. Worth a look |
  | `eyeDiff max N` | `eyeDiffMax` > 25 | An eye height consistently off from the server's |

  The queue fields are deliberately **not** flagged. Once Adaptive Buffering is switched on, they
  become routine for every laggy player.

### Usage scenarios

1. **"That player is warping" or "my shots don't register."** Look the player up in the table.
   - High `Late`, a low `≤2 ticks`, several `Gaps >100ms` or many `Lost`: their connection is the
     cause, and you can tell them so with numbers.
   - Clean numbers: look elsewhere, such as the map, server load, or the player complaining.
2. **Player problem or server problem?** If **every** player's lateness rises on the same day, the
   cause is the server or the host network.
   - Check `tickMs` in the raw lines: above 10 means the server was struggling to keep its tick
     rate.
   - The report doesn't show `tickMs` yet (`open-items.md` item 15).
3. **Deciding on Adaptive Buffering.** If players regularly show over-slack episodes and gaps over
   100 ms, setting `bEnableAdaptiveBuffering=True` in `InstaGibPlus.ini` should make them move
   smoothly on everyone else's screen.
   - Players with good connections are unaffected.
   - Afterwards, the queue fields in the raw lines show who was buffered and by how much.
4. **Suspected lag switch.** One bad day proves nothing. Look for the **same player** with:
   - `gaps>100ms low-loss` on several days
   - an otherwise good ping
   - gaps that cluster around fights, if you can line them up with a demo using `at=`

   Then check ACE (HWID, IP history) and record a demo. Adaptive Buffering also takes away the
   advantage, whatever the cause. Spotting repeat offenders across days needs per-player history
   (`open-items.md` item 14).
5. **A DET flag** (`eyeRefused`, `shotRefused`, `switchMismatch`, …). These are rare.
   - The server already refused the client's version, so the player gained nothing from it.
   - A single occurrence is usually a netcode edge case.
   - The same player showing it repeatedly is worth a demo review.
6. **Reporting IG+ bugs.** You run the developer's `next-netcode` test build. Counters such as
   `shotRefused`, `switchMismatch`, `fireMoved` and translocator corrections are the evidence the
   IG+ developer needs. Quote the summary line with its `at=` time, and the map.

### What these lines cannot tell you

- Whether someone is aim-botting or wall-hacking. There is no aim data here beyond the
  eye-height check. That is ACE's job.
- Who is cheating, on its own. Every pattern above has an innocent explanation as well.
- What happened between summaries. A summary covers a whole map. IG+ also writes a per-event
  line for each disagreement (`[DET-HIT]` for hit and dead-shot disagreements, `[DET-TLOC]` for
  translocator ones), but in the last 10 days of FMJ logs there were none of either. The analyzer
  does not parse them.

### Sources

All links are pinned to commit `6fb37fce` of `rxut/InstaGibPlus` (branch `next-netcode`), which is
the build the server runs.

- [JITTER field comment (`IGPlus_ABLogSummary`)](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/Classes/bbPlayer.uc#L7465-L7503)
- [JITTER per-move counting (`IGPlus_ABNoteArrival`)](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/Classes/bbPlayer.uc#L7425-L7463)
- [Adaptive Buffering tuning constants and stat variables](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/Classes/bbPlayer.uc#L766-L843)
- [IG+ README: `bEnableAdaptiveBuffering`](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/README.md#benableadaptivebuffering)
- [DET field comment (`IGPlus_DetLogSummary`)](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/Classes/bbPlayer.uc#L6199-L6243)
- [DET counter variables](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/Classes/bbPlayer.uc#L535-L594)
- [Eye-height check (`IGPLUS_EYE_MAX_DIFF` = 24)](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/Classes/bbPlayer.uc#L603-L626)
- [`originFar` and `lostMoves` variables](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/Classes/bbPlayer.uc#L494-L519)
- [Where the summaries are written (`UTPure.uc`)](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/Classes/UTPure.uc#L577)
- [Deterministic-netcode design doc](https://github.com/rxut/InstaGibPlus/blob/6fb37fced933ff89daa9330c08d5a916c3e5c2b0/Docs/DETERMINISTIC-NETCODE.md)

If the server's IG+ package name changes, check these fields against the new build's source
before trusting this guide.

---

## Key files

| File | Purpose |
|---|---|
| `_system\config.ps1` | All user-facing settings |
| `_system\Bin\UT99 ServerLog Analyzer.ps1` | Main pipeline: fetch → digest → analysis → report |
| `_system\Bin\Setup.ps1` | One-time setup / validation |
| `_system\Bin\Register-DailyTask.ps1` | Scheduled-task registration (both the daily and the hourly archive task) |
| `_system\State\digest-history.json` | Trend history (day-over-day diffing) |
| `_system\State\last-run.json` | Last-run metrics |
| `FUTURE-FEATURES.md` | Backlog of deferred enhancements (4–9) |
| `Workspace Map.md` | Developer orientation: where each pipeline stage lives and how the pieces connect |

---

## Notes

- **`-forcelogflush` on the server would fix truncated session logs, but NFO's panel won't take
  it** (2026-11-09): the "starting line" field accepts a URL only and rejects any token with a dash
  or a space, and the switch has no `.ini` equivalent. Pending a different panel field or an answer
  from NFO support, treat every session log as missing its final unflushed block.
  Without the flag UT99 buffers its log in ~16 KB blocks, so
  the copy on the server — and therefore every fetch — stops short of what has actually happened,
  and the final partial block is lost outright when the process is killed at a restart. That is
  why a report's "Last log activity" can sit 45–60 minutes before the restart that ended the
  session. Measured locally on 2026-11-09: of a server's startup output, **22 lines** reached disk
  without the flag versus **75 lines** with it, the rest lost on kill. Cost is one disk write per
  log line, which is nothing at UT99's few-lines-per-second rate.
- Player IP addresses (PII) appear in the downloaded log and the report, which stay local in
  Dropbox. The digest sent to the API includes IP *counts*, not raw IP lists.
- Token usage is bounded by the deduplicated digest, so even very large logs cost roughly the
  same to analyze.
- Markdown tables (e.g. the Players & Connections table) are rendered with padded, column-aligned
  cells so the raw `.md` source lines up visually even without a markdown previewer. A literal
  `|` in a player name would otherwise break a table column; it's rendered as the look-alike
  character `¦` instead. Likewise, placeholders such as `<n>`, `<x>` and `<map>` (which the AI can
  echo into Findings text) are written as `‹n›`, `‹x›` and `‹map›` outside code spans, because
  Obsidian would otherwise read them as HTML tags and stop rendering the rest of the report.
