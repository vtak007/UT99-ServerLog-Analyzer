---
title: UT99 ServerLog Analyzer — Workspace Map
type: workspace-map
project: UT99 ServerLog Analyzer
path: D:\Dropbox\Computing1\BatchFiles_Scripts\Claude Projects\UT99\UT99 ServerLog Analyzer
repo: vtak007/UT99-ServerLog-Analyzer (public)
tags: [workspace-map, ut99, serverlog-analyzer]
---

# 🗺️ UT99 ServerLog Analyzer — Workspace Map

> [!NOTE]
> **What this is:** a PowerShell pipeline. It fetches the FMJ server's session logs over WinSCP,
> archives them, merges one day's sessions into a bounded digest, has the Claude API interpret
> the digest, and writes an Obsidian report.

Files: see the **Key Files** table in `CLAUDE.md`. Design notes and gotchas: `CLAUDE.md`.
Root causes and change log: `MEMORY.md`. Features and usage: `README.md`. Open work: `open-items.md`.

> [!WARNING]
> The repo is **public**. Raw logs and reports are kept outside the repo (see below).
> `.gitignore` keeps `_system\State\*`, `_system\Runlogs\*`, `*.xml` and `*.ini` out of git,
> since they hold player names, IPs and server details. Never add a secret to `config.ps1`,
> which is tracked.

## Pipeline / module map

Everything lives in one script, `_system\Bin\UT99 ServerLog Analyzer.ps1`. Its main flow is the
top-level `try { … }` at the end of the file.

```mermaid
flowchart LR
  A[Invoke-ServerFetch] --> B[Get-DaySessionLogs]
  B --> C[Get-ServerLogDigest]
  C --> D[duplicate-run guard]
  D --> E[Get-ShutdownEvents]
  E --> F[Get-Trend]
  F --> G[Invoke-ServerLogAnalysis]
  G --> H[New-ServerLogReport]
  H --> I[Save-DigestHistory + last-run.json]
```

| Stage | Key symbols | Note |
|---|---|---|
| Fetch & archive | `Invoke-ServerFetch`, `Get-RemoteSessionLog`, `Save-SessionArchive` | Downloads both remote logs to `State\staging`, then supersede-archives them by "Log file open" time. `-ArchiveOnly` exits after this stage |
| Pick the day | `Get-DaySessionLogs`, `Get-LogSessionDate` | Every archive that opened on the report date (default: yesterday; or `-Date`) |
| Digest | `Get-ServerLogDigest`, `Add-Signature`, `Get-WarningSignature` | One pass over all lines, routed by the `switch -Regex ($tag)` per log tag |
| IG+ net/detection | `Add-NetStat`, `Get-NetStatSummary` | `[JITTER-SUMMARY]`/`[DET-SUMMARY]` lines summed per player into `Digest.NetStats`, with flags from `Config.NetStatFlags` |
| Shutdowns | `Get-ShutdownEvents` | One row per server start |
| Trend | `Get-Trend`, `Get-DigestSignatureMap`, `Save-DigestHistory` | Baseline is the newest **earlier** date in the history |
| API | `ConvertTo-DigestText`, `Invoke-ServerLogAnalysis` | Digest text plus the system prompt (a here-string inside `Invoke-ServerLogAnalysis`), returned as JSON |
| Report | `New-ServerLogReport`, `Format-MdTable`, `Format-MdCell`, `Protect-MdAngleBrackets` | Section order follows the `## …` appends in `New-ServerLogReport` |
| Logging | `Write-RunLog` | Writes to `_system\Runlogs\run-*.log` |

**Entry points:**
- `UT99 ServerLog Analyzer.ps1`. Switches: `-NoFetch`, `-NoAnalysis`, `-ArchiveOnly`, `-Force`, `-LogFile`, `-Date`, `-ConfigPath`.
- `Setup.ps1`: one-time setup.
- `Register-DailyTask.ps1`: registers the scheduled tasks.

## Data stores & persistence

| Piece | Where | Written by / read by |
|---|---|---|
| Settings | `_system\config.ps1` (a hashtable, loaded at bootstrap as `$Config`) | read everywhere |
| Raw log archive (permanent, never wiped) | `D:\Dropbox\Gaming\UTLogs\ServerLogs\Raw Server Logs\server.yyyymmdd_hhmm.log` | `Save-SessionArchive` / `Get-DaySessionLogs` |
| Reports | `D:\Dropbox\Gaming\UTLogs\ServerLogs\FMJ Server Log Analysis <date>.md` | `New-ServerLogReport` |
| Staging | `_system\State\staging\` | `Get-RemoteSessionLog` |
| Trend history (last 90 dates) | `_system\State\digest-history.json` | `Save-DigestHistory` / `Get-Trend` |
| Last run | `_system\State\last-run.json` | main flow; read back by the duplicate-run guard |
| WinSCP session logs | `_system\State\winscp-*.xml` | `Get-RemoteSessionLog` |
| Unparseable API reply | `_system\State\api-raw-*.txt` | `Invoke-ServerLogAnalysis`, only when the JSON parse fails |

## External pieces (outside the repo)

- **Server:** the NFO-hosted FMJ server. Logs are fetched from `/System/server-old.log` and `/System/server.log`, download-only.
- **WinSCP:** `winscp.com` (path in `Config.WinSCPcomPath`) and the saved session `FMJ FTP Server`. Its credentials are kept by WinSCP, not here.
- **API key:** the User environment variable `UT99_ANALYZER_API_KEY`. It is set by `Setup.ps1` and is never `ANTHROPIC_API_KEY`.
- **API endpoint:** `https://api.anthropic.com/v1/messages`. The model is set in `Config.ApiModel`.
- **Scheduled tasks:** `UT99 ServerLog Analyzer - Daily` and `UT99 ServerLog Analyzer - Hourly Archive` (`-ArchiveOnly`), both registered by `Register-DailyTask.ps1`. Times are in `CLAUDE.md`.
- **IG+ source** for the field meanings: `github.com/rxut/InstaGibPlus`, `next-netcode` branch. See MEMORY PROJECT CONVENTIONS.
- **Tests:** there is no test suite. Test offline with `-NoFetch -NoAnalysis -Date <day>`, or with a scratch script that dot-sources the functions through the PowerShell AST and calls `Get-ServerLogDigest` directly.

## Data schema

```jsonc
// digest-history.json: an array, one entry per report date
{ "date": "yyyy-MM-dd", "warningTotal": N, "swTotal": N, "errorTotal": N, "restarts": N,
  "uniqueIPs": N, "playerSessions": N, "peakConcurrent": N,
  "signatures": { "<bucket>|<signature>": N }  // bucket: err | sw | warn | ac | pkg
}
// last-run.json
{ "last_run_utc", "source_log", "session_open", "report_path", "line_count",
  "warnings", "script_warnings", "hard_errors", "unique_ips", "player_sessions",
  "unique_players", "peak_concurrent", "new_signatures" }
```

## Root-level notes (not code)

| File | Status |
|---|---|
| `FUTURE-FEATURES.md` | Feature backlog |
| `Live Log Fetch Plan.md` | Plan for the live-log fetch. Implemented; kept for history |
| `Capture Manual Restarts.md` | Obsolete plan. Superseded by the day-merge (see `CLAUDE.md`) |
| `IGPlus-Issue-AccessedNone-draft.md` | Draft bug report for IG+ (an older build) |

## Git

- Remote: `origin`, `vtak007/UT99-ServerLog-Analyzer`.
- Workflow: a feature branch, then `--no-ff` merge to `main`, then push. Docs are updated last, after testing.
- `.gitattributes` sets line endings: `*.md` LF, `*.ps1` CRLF.

## Working notes

Run a day by hand: `& ".\_system\Bin\UT99 ServerLog Analyzer.ps1" -NoFetch -Date yyyy-MM-dd -Force`. Add `-NoAnalysis` to skip the API call.

| I want to… | Go to |
|---|---|
| Parse a new log line type | `Get-ServerLogDigest`, its `switch -Regex ($tag)` block |
| Change what the AI is told | the system-prompt here-string in `Invoke-ServerLogAnalysis`, and `ConvertTo-DigestText` |
| Add or reorder a report section | `New-ServerLogReport` |
| Tune the IG+ flags | `Config.NetStatFlags` (defaults in `Get-NetStatSummary`) |
| Hide a recurring finding | `Config.SuppressedFindingsMaps` / `SuppressedFindingsPatterns` |
| Change the fetch or archive rules | `Get-RemoteSessionLog`, `Save-SessionArchive` |
| Change the trend baseline / NEW detection | `Get-Trend` |
| Change the schedule | `Register-DailyTask.ps1` |
