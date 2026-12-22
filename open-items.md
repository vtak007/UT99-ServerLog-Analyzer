# UT99 ServerLog Analyzer — Open Items

## Status

| #    | Item                                               | Status                                           |
| ---- | -------------------------------------------------- | ------------------------------------------------ |
| 3    | Why `/System/server-old.log` goes missing          | Open — closes via item 7                         |
| 4    | Does it track manual vs NFO restarts               | Open — needs your manual-restart times           |
| 6    | 14-day cleanup of run logs and WinSCP XMLs         | Deferred 2026-11-09                              |
| 7    | NFO support message (3 questions)                  | Deferred 2026-11-12 — draft ready                |
| 16   | AI summary no longer calls the log span uptime     | Open — waiting on a multi-session report         |
| 17   | AI summary quotes the day's unique player total    | Open — waiting on a multi-session report         |
| 18   | Findings filter hides only cosmetic issues         | Open — check over the next few reports           |

## VERIFY

16. AI summary wording on running time. **When:** the first report dated 2026-12-22 or later that has
    a `## Sessions` table (only days with two or more server starts have one). **Pass:** any running
    time in the summary matches the "Total logged time" line under that table, and the longer
    `Log covers` span is not called uptime or how long the server ran.
17. AI summary's unique player count, checked on the same report. **Pass:** it matches "Unique players"
    in the Health Dashboard, not one session's row. **If 16 or 17 fails:** tighten the system prompt
    in `Invoke-ServerLogAnalysis`.
18. Findings impact filter. For the next few reports, compare the "cosmetic findings not shown" count
    with the `Finding hidden (no impact)` titles in `_system\Runlogs\`. **Pass:** nothing that affects
    play or the server was hidden, and nothing cosmetic is shown. **If it fails:** adjust the IMPACT
    rules in the `Invoke-ServerLogAnalysis` prompt.

## WATCH

3. Why `/System/server-old.log` goes missing. Hourly data 2026-11-08/09: present 18:15, absent
   19:15 through 03:15 (restart 18:19), present from 04:15 (restart 03:55) — so some restarts both
   fail to create it and remove the copy that was there. Shutdown cleanliness cannot be the
   discriminator: every recent archive ends mid-line with an unflushed buffer, and only 1 of ~80
   archives carries a `Log file closed` marker, so there is no variation to correlate against.
   No longer a data-loss risk — the hourly task captures the session either way.
4. Whether `server-old.log` going missing tracks manual vs NFO-initiated restarts. **Needs from you:**
   a running list of the times you restart the server manually (the logs cannot tell manual from
   NFO-initiated — both log "No reason logged", item 9). After a few weeks, cross-check that list
   against the hourly WinSCP XMLs (present/absent at the :15 fetch after each restart) in one pass.
   Needs several restarts of each kind; "no pattern" is a valid result, and a yes on item 7.1
   would answer this together with item 3.

## DECIDE

6. Add a 14-day cleanup of old run logs and WinSCP XML files — **deferred 2026-11-09**. Current
   volume: 167 run logs (713 KB) and 172 XMLs (685 KB) back to 2026-08-03, growing ~48 files a day.
7. Send the NFO support message (drafted 2026-11-09; **deferred 2026-11-12**), covering three things:
    1. Whether their restart wrapper or control-panel stop/start touches `/System/*.log` — a yes
       closes item 3.
    2. Whether there is any way to pass the engine switch `-forcelogflush` on the server command
       line, given that the "starting line" field rejects dashes and spaces — would retire item 13.
    3. **Low priority:** whether their `/Logs/server.yyyymmdd_hhmm.log` rotation script can be
       revived. Not required (see item 10), but it is the only thing that would close the
       restart-storm gap in item 11.

## BLOCKED

None.

## Known limitations

Items 8–13 are known limitations, not open work. They live in `CLAUDE.md` under
**Known limitations** (numbering kept so references here still resolve).

## Git Actions Outstanding

None.
