<#
.SYNOPSIS
    UT99 ServerLog Analyzer - downloads the FMJ server's session logs
    (server-old.log and the live server.log) via WinSCP, analyzes the newest
    with Claude, and writes a professional Obsidian-flavored markdown report.

.DESCRIPTION
    Designed to run unattended on a daily schedule via Windows Task Scheduler,
    or interactively from a PowerShell prompt.

    Workflow:
        1. Connect to the server via WinSCP using the saved session and
           download BOTH /System/server-old.log (the previous, closed session -
           often absent) and /System/server.log (the live session). Archive
           both under their own "Log file open" times so no session is lost,
           and analyze whichever is newest.
        2. Deterministically pre-scan the log (regex) into a bounded digest:
           header facts, tag histogram, and deduped issue signatures with
           counts (errors, warnings, Accessed None script warnings, network,
           anti-cheat/integrity, package/version).
        3. Send only the digest to Claude for interpretation, severity rating,
           root-cause and proposed solutions.
        4. Render a clean Obsidian markdown report to the log folder.

.PARAMETER ConfigPath
    Path to config.ps1. Defaults to ..\config.ps1 next to this script.

.PARAMETER NoFetch
    Skip the server download. Use with -LogFile to reprocess a local log.

.PARAMETER NoAnalysis
    Skip the Claude API call. Produces a report from deterministic data only
    (no findings/solutions). Useful for testing parsing without API cost.

.PARAMETER ArchiveOnly
    Download and archive the server logs under their "Log file open" names,
    then exit - no digest, no API call, no report. Run this after a manual
    server restart (before NFO's own restart overwrites server-old.log).

.PARAMETER Force
    Analyze even when the digest is unchanged since the last run. Without it,
    a run whose session and line count both match last-run.json exits 0 before
    the API call instead of regenerating an identical report.

.PARAMETER LogFile
    Analyze a specific local log file instead of the freshly downloaded one.

.PARAMETER Date
    The day to report (yyyy-MM-dd): every archived session that opened on it is
    merged into one report. Default: yesterday. With -LogFile it only labels the
    report, and that single file is analyzed.

.EXAMPLE
    .\UT99 ServerLog Analyzer.ps1
    # Normal run: download server-old.log, analyze, write report.

.EXAMPLE
    .\UT99 ServerLog Analyzer.ps1 -NoFetch -NoAnalysis -LogFile "D:\Dropbox\Gaming\UTLogs\ServerLogs\FMJ Server Log 2026-08-02.log"
    # Offline parse test: no download, no API call.
#>
[CmdletBinding()]
param(
    [string]   $ConfigPath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'config.ps1'),
    [switch]   $NoFetch,
    [switch]   $NoAnalysis,
    [switch]   $ArchiveOnly,
    [switch]   $Force,
    [string]   $LogFile,
    [datetime] $Date
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

# ========================================================================== #
#  Bootstrap                                                                  #
# ========================================================================== #

if (-not (Test-Path $ConfigPath)) {
    throw "Config file not found at $ConfigPath. Run Setup.ps1 or edit config.ps1 first."
}
$Config = & $ConfigPath

$LogFolder    = $Config.LocalLogFolder
$RawLogFolder = Join-Path $LogFolder $Config.RawLogSubfolder
$SystemFolder = $Config.SystemFolder
$StateFolder  = Join-Path $SystemFolder 'State'
$RunLogFolder = Join-Path $SystemFolder 'Runlogs'

foreach ($p in @($LogFolder, $RawLogFolder, $SystemFolder, $StateFolder, $RunLogFolder)) {
    if (-not (Test-Path $p)) { $null = New-Item -ItemType Directory -Force -Path $p }
}

$RunStarted = Get-Date
$RunLogFile = Join-Path $RunLogFolder ("run-" + $RunStarted.ToString('yyyy-MM-dd-HHmmss') + ".log")

function Write-RunLog {
    param([string]$Level = 'INFO', [string]$Message)
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "[$ts] [$Level] $Message"
    Add-Content -Path $RunLogFile -Value $line
    if ($Level -eq 'ERROR')     { Write-Host $line -ForegroundColor Red }
    elseif ($Level -eq 'WARN')  { Write-Host $line -ForegroundColor Yellow }
    else { Write-Host $line }
}

Write-RunLog INFO "UT99 ServerLog Analyzer starting (PID $PID)"
Write-RunLog INFO "Config: $ConfigPath"
Write-RunLog INFO "Log/report folder: $LogFolder"

# ========================================================================== #
#  Step 1 - Fetch the session logs via WinSCP                                 #
# ========================================================================== #

function Invoke-ServerFetch {
    <#
        Fetches BOTH remote logs, archives both, and returns the archive path of the
        newest session (by "Log file open" time). Which sessions get reported is decided
        separately, from the archive, by Get-DaySessionLogs.

        /System/server-old.log is the complete, closed previous session - preferred when
        present, but NOT reliably present: on 2026-10-31 it was absent despite a restart
        at 03:05 that should have created it, and that session was lost for good. So a
        failed fetch of it is a WARN, not an error. /System/server.log is the live session
        and exists whenever the server runs, making it the dependable source.

        Archiving both means a session is never lost when the server restarts again.

        Returns the local archive path, or $null if fetch was skipped.
    #>
    if ($NoFetch) {
        Write-RunLog INFO "Skipping fetch (-NoFetch)."
        return $null
    }

    $candidates = @()

    # 1. Previous (closed) session - optional, frequently absent.
    try {
        $candidates += Get-RemoteSessionLog -RemotePath $Config.RemoteLogPath
    } catch {
        Write-RunLog WARN ("{0} not fetched ({1}). Expected when the server has not rotated since the last run." -f $Config.RemoteLogPath, $_.Exception.Message)
    }

    # 2. Live session - the dependable source.
    try {
        $candidates += Get-RemoteSessionLog -RemotePath $Config.RemoteLivePath
    } catch {
        if (-not $candidates.Count) { throw }
        Write-RunLog WARN ("{0} not fetched ({1}); continuing with the previous session only." -f $Config.RemoteLivePath, $_.Exception.Message)
    }

    if (-not $candidates.Count) { throw "No log could be fetched from the server." }

    $chosen = @($candidates | Sort-Object Opened -Descending)[0]
    Write-RunLog INFO ("Newest session on the server: {0} (opened {1})" -f (Split-Path $chosen.Path -Leaf), $chosen.Opened.ToString('yyyy-MM-dd HH:mm'))
    return $chosen.Path
}

function Get-RemoteSessionLog {
    <#
        Downloads one remote log into _system\State\staging via WinSCP, then archives it
        through Save-SessionArchive. Returns the Save-SessionArchive result, or throws if
        the fetch failed.

        NOTE: existence is tested ONLY by attempting the download. FTP directory listings
        on this host return stale metadata - on 2026-10-31 an ls reported /System/server.log
        as 17,730 bytes modified 03:05 while the real file was 378,178 bytes with activity
        through 12:44 - so no ls-based pre-check may be added here, and no decision may
        depend on a listed size or mtime.
    #>
    param([Parameter(Mandatory)][string]$RemotePath)

    if (-not (Test-Path $Config.WinSCPcomPath)) {
        throw "WinSCP.com not found at $($Config.WinSCPcomPath). Install WinSCP 6.5+ or update WinSCPcomPath in config.ps1."
    }

    $staging = Join-Path $StateFolder 'staging'
    if (-not (Test-Path $staging)) { $null = New-Item -ItemType Directory -Force -Path $staging }
    $staged = Join-Path $staging (($RemotePath -split '/')[-1])
    Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue

    $wscpLines = @(
        'option batch abort'
        'option confirm off'
        'option transfer binary'
        'option reconnecttime 30'
        ('open "{0}"' -f $Config.WinSCPSessionName)
        ('get "{0}" "{1}\"' -f $RemotePath, $staging)
        'exit'
    )
    $stamp      = Get-Date -Format 'yyyy-MM-dd-HHmmss-fff'
    $tempScript = Join-Path $env:TEMP ("ut99srvfetch-{0}.wscp" -f $stamp)
    $wscpXmlLog = Join-Path $StateFolder ("winscp-{0}.xml" -f $stamp)
    Set-Content -Path $tempScript -Value ($wscpLines -join "`r`n") -Encoding ASCII

    Write-RunLog INFO ("Fetching {0} from server..." -f $RemotePath)
    $stdout = & $Config.WinSCPcomPath /script=$tempScript /xmllog=$wscpXmlLog /xmlgroups 2>&1 | Out-String
    $exit = $LASTEXITCODE
    Remove-Item $tempScript -Force -ErrorAction SilentlyContinue

    Add-Content -Path $RunLogFile -Value ("----- WinSCP stdout ({0}) -----" -f $RemotePath)
    Add-Content -Path $RunLogFile -Value $stdout
    Add-Content -Path $RunLogFile -Value "----- end WinSCP stdout -----"

    if ($exit -ne 0) {
        Write-RunLog ERROR "WinSCP exit code $exit for $RemotePath. See $wscpXmlLog and run log for details."
        throw "WinSCP fetch of $RemotePath failed (exit $exit)."
    }
    if (-not (Test-Path -LiteralPath $staged)) { throw "WinSCP reported success but $staged was not created." }

    return Save-SessionArchive -StagedPath $staged -RemotePath $RemotePath
}

function Save-SessionArchive {
    <#
        Archives a staged log as server.<yyyyMMdd_HHmm>.log in RawLogFolder, named from
        its own "Log file open" time. RawLogFolder is a permanent, never-wiped archive.

        Supersede rule: a staged file LARGER than an existing archive of the same session
        replaces it, because a longer capture of a monotonically appended log is a strict
        superset. That is the normal case when the live server.log is fetched again while
        the same session is still running. Otherwise the existing archive is kept and the
        staged copy discarded. (This replaces the old never-overwrite rule, which would
        reject every refreshed capture of a still-running session.)

        Returns Path / Opened / Archived; Archived is $true if this call wrote the archive.
    #>
    param(
        [Parameter(Mandatory)][string]$StagedPath,
        [Parameter(Mandatory)][string]$RemotePath
    )

    $opened = Get-LogSessionDate -Path $StagedPath
    if (-not $opened) { throw "No 'Log file open' timestamp found in $RemotePath; cannot name the archive copy." }

    $name      = 'server.{0}.log' -f $opened.ToString('yyyyMMdd_HHmm')
    $dest      = Join-Path $RawLogFolder $name
    $stagedLen = (Get-Item -LiteralPath $StagedPath).Length
    $archived  = $false

    if (Test-Path -LiteralPath $dest) {
        $destLen = (Get-Item -LiteralPath $dest).Length
        if ($stagedLen -gt $destLen) {
            Move-Item -LiteralPath $StagedPath -Destination $dest -Force
            $archived = $true
            Write-RunLog INFO ("Superseded {0}: {1:N0} -> {2:N0} bytes (same session, more data)." -f $name, $destLen, $stagedLen)
        } else {
            Remove-Item -LiteralPath $StagedPath -Force -ErrorAction SilentlyContinue
            Write-RunLog INFO ("{0} already archived at {1:N0} bytes; fetched copy ({2:N0} bytes) is not longer - keeping the archive." -f $name, $destLen, $stagedLen)
        }
    } else {
        Move-Item -LiteralPath $StagedPath -Destination $dest
        $archived = $true
        Write-RunLog INFO ("Archived new session log: {0} ({1:N0} bytes)" -f $name, $stagedLen)
    }

    return [pscustomobject]@{ Path = $dest; Opened = $opened; Archived = $archived }
}

# ========================================================================== #
#  Step 2 - Deterministic pre-scan into a bounded digest                      #
# ========================================================================== #

function Get-LogSessionDate {
    param([Parameter(Mandatory)][string]$Path)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $head = Get-Content -LiteralPath $Path -TotalCount 60 -Encoding UTF8
    foreach ($l in $head) {
        if ($l -match 'Log file open,\s+(\d{1,2}/\d{1,2}/\d{2,4})\s+(\d{2}:\d{2}:\d{2})') {
            foreach ($fmt in @('MM/dd/yy HH:mm:ss','MM/dd/yyyy HH:mm:ss','M/d/yy HH:mm:ss','M/d/yyyy HH:mm:ss')) {
                try { return [datetime]::ParseExact(($matches[1] + ' ' + $matches[2]), $fmt, $inv) } catch {}
            }
        }
    }
    return $null
}

function Get-DaySessionLogs {
    <#
        Returns every archived session that OPENED on the given day, oldest first. Archive
        names carry the session's own "Log file open" time, so the name alone selects them.
        Selecting by open date (rather than "newer than the last report") still includes a
        session that kept growing after an earlier report.
    #>
    param([Parameter(Mandatory)][datetime]$Day)
    $mask = 'server.{0}_*.log' -f $Day.ToString('yyyyMMdd')
    return @(Get-ChildItem -LiteralPath $RawLogFolder -Filter $mask -File | Sort-Object Name | ForEach-Object FullName)
}

function Get-ShutdownEvents {
    <#
        One event per server start in the digest: that start proves the session before it
        ended, so its "Log file open" time is the "down by" time. The session before the
        first one is read from the previous archive. A reason exists only when the server
        stopped itself (crash text, or a clean "Log file closed"); an outside kill leaves
        nothing. LastActivity always reads early and this is NOT downtime: the final partial
        16 KB block (~280 lines) is never flushed, which spans ~40 minutes of an idle server
        or seconds of a busy one. Only -forcelogflush on the server fixes it.
    #>
    param([Parameter(Mandatory)]$Digest, [Parameter(Mandatory)][string[]]$SourceLogs)

    $archiveName = '^server\.\d{8}_\d{4}\.log$'
    $ended = $null
    $leaf  = Split-Path $SourceLogs[0] -Leaf
    if ($leaf -match $archiveName) {
        $prev = Get-ChildItem -LiteralPath $RawLogFolder -Filter 'server.*.log' -File |
                Where-Object { $_.Name -match $archiveName -and $_.Name -lt $leaf } |
                Sort-Object Name | Select-Object -Last 1
        if ($prev) { $ended = @((Get-ServerLogDigest -Path $prev.FullName -TopN 1).Sessions) | Select-Object -Last 1 }
    }

    $events = foreach ($s in $Digest.Sessions) {
        if ($ended) {
            $reason = if ($ended.Crash) { 'Crash: ' + $ended.Crash }
                      elseif ($ended.Closed) { 'Clean exit' }
                      else { 'No reason logged' }
            if ($reason.Length -gt 220) { $reason = $reason.Substring(0, 220) + '...' }
            # A session that closed its own log recorded the exact time; use it.
            $downBy = if ($ended.Closed) { $ended.Last } else { $s.First }
            [pscustomobject]@{ DownBy = $downBy; LastActivity = $ended.Last; Reason = $reason; IsCrash = [bool]$ended.Crash }
        }
        $ended = $s
    }
    return @($events)
}

function Add-Signature {
    param([hashtable]$Dict, [string]$Sig, [string]$Example, [string]$Map)
    if ([string]::IsNullOrWhiteSpace($Sig)) { return }
    if ($Dict.ContainsKey($Sig)) {
        $o = $Dict[$Sig]; $o.Count++
    } else {
        $o = [pscustomobject]@{ Signature = $Sig; Count = 1; Example = $Example; Maps = @{} }
        $Dict[$Sig] = $o
    }
    if ($Map) {
        if ($o.Maps.ContainsKey($Map)) { $o.Maps[$Map]++ } else { $o.Maps[$Map] = 1 }
    }
}

function Add-NetStat {
    # Folds one IGPlus [JITTER-SUMMARY] or [DET-SUMMARY] line (one per player per map) into a
    # per-player aggregate. Only these aggregates reach the API and the report - never the lines.
    param([hashtable]$Dict, [string]$Kind, [string]$Name, [string]$Fields)
    # A log captured mid-write ends mid-line; a summary cut short (no closing 'at=' field) would
    # read its missing fields as 0 (e.g. under2Ticks=0%), so it is skipped.
    if ($Fields -notmatch '\bat=\d') { return }
    $v = @{}
    foreach ($m in [regex]::Matches($Fields, '(\w+)=(-?[\d.]+)%?')) { $v[$m.Groups[1].Value] = [double]$m.Groups[2].Value }
    if (-not $Dict.ContainsKey($Name)) {
        $Dict[$Name] = [pscustomobject]@{
            Name = $Name; Maps = 0; Moves = 0.0; LateWSum = 0.0; Under2WSum = 0.0
            LateMsMax = 0.0; GapMsMax = 0.0; Gaps100 = 0; LongMoves = 0; LostMoves = 0
            PingSum = 0.0; PingN = 0
            DetMaps = 0; Det = @{}; EyeDiffMax = 0.0
        }
    }
    $a = $Dict[$Name]
    if ($Kind -eq 'JITTER') {
        $mv = [double]$v['moves']
        $a.Maps++; $a.Moves += $mv
        $a.LateWSum   += $mv * [double]$v['lateMsAvg']
        $a.Under2WSum += $mv * [double]$v['under2Ticks']
        $a.LateMsMax = [math]::Max($a.LateMsMax, [double]$v['lateMsMax'])
        $a.GapMsMax  = [math]::Max($a.GapMsMax,  [double]$v['gapMsMax'])
        $a.Gaps100   += [int]$v['gaps100']; $a.LongMoves += [int]$v['longMoves']; $a.LostMoves += [int]$v['lostMoves']
        if ($v.ContainsKey('ping')) { $a.PingSum += $v['ping']; $a.PingN++ }
        # The queuedMoves/stalls/overCapMs/... fields are IG+ Adaptive Buffering activity: 0 while
        # bEnableAdaptiveBuffering is off, routine for laggy players once it is on. Not a cheat
        # signal, so they are not collected.
    } else {
        $a.DetMaps++
        foreach ($k in $v.Keys) { if ($a.Det.ContainsKey($k)) { $a.Det[$k] += $v[$k] } else { $a.Det[$k] = $v[$k] } }
        $a.EyeDiffMax = [math]::Max($a.EyeDiffMax, [double]$v['eyeDiffMax'])
    }
}

function Get-NetStatSummary {
    # Turns the per-player aggregates into table rows with outlier flags. Thresholds come from
    # Config.NetStatFlags; the defaults below were set from 10 days of logs (Nov 2026) so a
    # normal day flags almost nobody. A flag is a lead to look at, not a verdict.
    param([hashtable]$Dict)
    $t = @{ MinMoves = 2000; Under2TicksMin = 97; LateMsMax = 250; FreezeMs = 1000; Gaps100Min = 10
            LowLossPct = 0.05; EyeDiffMax = 25
            DetCounters = @('rejects','late','jumpDropped','lateSpot','shotRefused','switchMismatch','clockHolds',
                            'hitClientOnly','hitServerOnly','hitHeadDiff','hitDrawnDiff','deadShotHits','fireMoved',
                            'originFar','eyeRefused','landedApart','throwApart')
            DetCounterMin = @{ eyeRefused = 2 } }   # per-counter day total needed to flag (default 1)
    if ($Config.NetStatFlags) { foreach ($k in $Config.NetStatFlags.Keys) { $t[$k] = $Config.NetStatFlags[$k] } }

    @(foreach ($a in $Dict.Values) {
        $lateAvg = if ($a.Moves -gt 0) { $a.LateWSum / $a.Moves } else { 0 }
        $under2  = if ($a.Moves -gt 0) { $a.Under2WSum / $a.Moves } else { 100 }
        $lossPct = if ($a.Moves -gt 0) { 100.0 * $a.LostMoves / $a.Moves } else { 0 }
        $flags = [System.Collections.Generic.List[string]]::new()
        if ($a.Moves -ge $t.MinMoves) {
            if ($under2 -lt $t.Under2TicksMin)  { $flags.Add(('timing {0:0.#}% ≤2 ticks' -f $under2)) }
            if ($a.LateMsMax -gt $t.LateMsMax)  { $flags.Add(('late max {0:0}ms' -f $a.LateMsMax)) }
            if ($a.GapMsMax -ge $t.FreezeMs)    { $flags.Add(('freeze {0:0}ms' -f $a.GapMsMax)) }
            if ($a.Gaps100 -ge $t.Gaps100Min) {
                # Many long gaps with almost no lost moves = packets held, not dropped.
                $flags.Add(('gaps>100ms ×{0}{1}' -f $a.Gaps100, $(if ($lossPct -lt $t.LowLossPct) { ' low-loss' } else { '' })))
            }
        }
        foreach ($k in $t.DetCounters) {
            $min = if ($t.DetCounterMin -and $t.DetCounterMin.ContainsKey($k)) { [math]::Max(1, [double]$t.DetCounterMin[$k]) } else { 1 }   # min below 1 would match players without the counter
            if ($a.Det[$k] -ge $min) { $flags.Add(('DET {0}={1}' -f $k, $a.Det[$k])) } }
        if ($a.EyeDiffMax -gt $t.EyeDiffMax) { $flags.Add(('eyeDiff max {0:0.#}' -f $a.EyeDiffMax)) }
        [pscustomobject]@{
            Name = $a.Name; Maps = [math]::Max($a.Maps, $a.DetMaps); Moves = [int64]$a.Moves
            LateAvg = $lateAvg; LateMax = $a.LateMsMax; Under2 = $under2; GapMax = $a.GapMsMax
            Gaps100 = $a.Gaps100; Lost = $a.LostMoves
            Ping = if ($a.PingN -gt 0) { $a.PingSum / $a.PingN } else { $null }
            Flags = @($flags)
        }
    }) | Sort-Object @{ Expression = { $_.Flags.Count -gt 0 }; Descending = $true }, @{ Expression = 'Moves'; Descending = $true }
}

function Get-WarningSignature {
    param([string]$Msg)
    $s = $Msg
    $s = $s -replace '"[^"]*"', '"<x>"'
    $s = $s -replace "'[^']*'", "'<x>'"
    $s = $s -replace '\bDM-[A-Za-z0-9_]+', '<map>'
    $s = $s -replace '-?\d+(\.\d+)?', '<n>'
    return ($s -replace '\s+', ' ').Trim()
}

function Get-ServerLogDigest {
    # -Path takes several files to merge a day's sessions. Each is read separately so a
    # capture ending mid-line cannot run into the next file's first line.
    param([Parameter(Mandatory)][string[]]$Path, [int]$TopN = 25)

    $lines = @(foreach ($p in $Path) { Get-Content -LiteralPath $p -Encoding UTF8 })
    $lineCount = $lines.Count

    $tagHist = [ordered]@{}
    $warnDict = @{}; $swDict = @{}; $errDict = @{}; $acDict = @{}; $pkgDict = @{}
    $netStats = @{}       # player -> IGPlus JITTER/DET aggregate (Add-NetStat)
    $failLoadDict = @{}   # verbatim 'Failed to load "<name>": ...' messages, real names kept, counted
    $maps = [System.Collections.Generic.List[string]]::new()
    $mapSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $mutators = [System.Collections.Generic.List[string]]::new()
    $serverPackages = [System.Collections.Generic.List[string]]::new()
    $ipSet = [System.Collections.Generic.HashSet[string]]::new()
    $engineVersion = ''; $commandLine = ''; $baseDir = ''
    $logOpen = ''; $logClosed = ''
    $restarts = 0
    $netOpens = 0; $netCloses = 0; $disconnects = 0; $timeouts = 0
    $currentMap = '(startup)'; $mapRounds = 0

    # Connection/player analytics collectors (Feature 3).
    $opens       = [System.Collections.Generic.List[object]]::new()   # ordered; index i == TcpipConnection i
    $closesByIdx = @{}                                                 # TcpipConnection index -> close datetime
    $playerByKey = @{}                                                 # "session|ip:port" -> player name

    # Per-session state. TcpipConnection numbers restart at 0 with each server start, so
    # $idxBase maps a session's connection number onto its position in $opens.
    $sessions = [System.Collections.Generic.List[object]]::new()
    $cur = $null; $idxBase = 0
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $parseTs = {
        param($s)
        foreach ($fmt in @('MM/dd/yy HH:mm:ss','M/d/yy HH:mm:ss','MM/dd/yyyy HH:mm:ss','M/d/yyyy HH:mm:ss')) {
            try { return [datetime]::ParseExact($s, $fmt, $inv) } catch {}
        }
        return $null
    }

    # Log coverage window. The engine stamps no per-line time, and a rotated log
    # has no 'Log file closed' marker, so the window is derived from every
    # timestamp format that does appear, and min/max'd.
    #   Log file open, MM/dd/yy HH:mm:ss
    #   NetComeGo Open/Close       MM/dd/yy HH:mm:ss
    #   MapVote  ... yyyy/MM/dd Time > HH:mm:ss.fff
    #   ACE      ... [TIME] dd-MM-yyyy / HH:mm:ss   (day first)
    $firstTs = $null; $lastTs = $null
    $parseAnyTs = {
        param($b)
        if ($b -match '\b(\d{4}/\d{2}/\d{2})\s+Time\s*>\s*(\d{2}:\d{2}:\d{2})') {
            try { return [datetime]::ParseExact(($matches[1] + ' ' + $matches[2]), 'yyyy/MM/dd HH:mm:ss', $inv) } catch { return $null }
        }
        if ($b -match '\[TIME\]\s+(\d{2}-\d{2}-\d{4})\s*/\s*(\d{2}:\d{2}:\d{2})') {
            try { return [datetime]::ParseExact(($matches[1] + ' ' + $matches[2]), 'dd-MM-yyyy HH:mm:ss', $inv) } catch { return $null }
        }
        if ($b -match '\b(\d{1,2}/\d{1,2}/\d{2,4}\s+\d{2}:\d{2}:\d{2})\b') {
            return (& $parseTs $matches[1])
        }
        return $null
    }

    foreach ($line in $lines) {
        if ($line -match '^(\w+):\s?(.*)$') {
            $tag = $matches[1]; $body = $matches[2]
        } else { continue }

        if ($tagHist.Contains($tag)) { $tagHist[$tag]++ } else { $tagHist[$tag] = 1 }

        switch -Regex ($tag) {
            '^Init$' {
                if ($body -match '^Revision:\s+(\S+)')      { $rev = $matches[1] }
                if ($body -match '^Version:\s+(\S+)')       { $engineVersion = $matches[1] }
                if ($body -match '^Command line:\s+(.*)$')  { $commandLine = $matches[1] }
                if ($body -match '^Base directory:\s+(.*)$'){ $baseDir = $matches[1] }
            }
            '^Log$' {
                if ($body -match '^Log file open,\s+(.*)$') {
                    if (-not $logOpen) { $logOpen = $matches[1] }
                    $restarts++
                    # New server start: config fields describe the latest session.
                    $idxBase = $opens.Count; $currentMap = '(startup)'; $commandLine = ''
                    $mutators.Clear(); $serverPackages.Clear()
                    $cur = [pscustomobject]@{
                        First = $null; Last = $null; LastOpen = $null; LastClose = $null
                        Closed = $false; CrashNext = $false; Crash = ''
                        Maps = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                        Players = [System.Collections.Generic.HashSet[string]]::new()
                        Warnings = 0; ScriptWarnings = 0; Errors = 0
                    }
                    $sessions.Add($cur)
                }
                if ($body -match '^Log file closed,\s+(.*)$') { $logClosed = $matches[1]; if ($cur) { $cur.Closed = $true } }
                if ($body -match '^Server Package:\s+(\S+)') {
                    $sp = $matches[1]; if (-not $serverPackages.Contains($sp)) { $serverPackages.Add($sp) }
                }
                if ($body -match '^LoadMap:\s+([A-Za-z0-9_\-]+\.unr)') {
                    $mp = $matches[1]; if ($mapSet.Add($mp)) { $maps.Add($mp) }
                    if ($cur) { $null = $cur.Maps.Add($mp) }
                    $currentMap = $mp                       # track active map for attribution
                    $mapRounds++                            # counts repeats (each map load = a round)
                }
                elseif ($body -match '^Browse:\s+([A-Za-z0-9_\-]+\.unr)') {
                    $mp = $matches[1]; if ($mapSet.Add($mp)) { $maps.Add($mp) }
                    if ($cur) { $null = $cur.Maps.Add($mp) }
                    $currentMap = $mp
                }
            }
            '^Critical$' {
                # The line after "appError called:" is the actual error; the rest is the stack.
                if ($cur -and $body.Trim()) {
                    if ($body -match '^appError called')  { $cur.CrashNext = $true }
                    elseif ($cur.CrashNext)               { $cur.Crash = $body.Trim(); $cur.CrashNext = $false }
                    elseif (-not $cur.Crash)              { $cur.Crash = $body.Trim() }
                }
            }
            '^Warning$'       { Add-Signature $warnDict (Get-WarningSignature $body) $body $currentMap; if ($cur) { $cur.Warnings++ } }
            '^ScriptWarning$' {
                $sig = $null
                if ($body -match '\(Function\s+([^)]+?):[0-9A-Fa-f]+\)\s+(.*)$') {
                    # Keep the offending variable name (e.g. 'Weapon', 'Receiver') - it's diagnostic.
                    $sig = ($matches[1] + '  ' + $matches[2]).Trim()
                } else {
                    $sig = Get-WarningSignature $body
                }
                Add-Signature $swDict $sig $body $currentMap
                if ($cur) { $cur.ScriptWarnings++ }
            }
            '^(UTPure|IGPlus|NSC)$' {
                # IG+ per-player net/detection summaries are aggregated, not signatured: before this,
                # every DET-SUMMARY line matched 'reject' (its 'rejects=' field) and landed in the
                # anti-cheat bucket as one long signature per player.
                if ($tag -eq 'IGPlus' -and $body -match '^\[(JITTER|DET)-SUMMARY\]\s+(\S+)\s+(.*)$') {
                    Add-NetStat $netStats $matches[1] $matches[2] $matches[3]
                }
                elseif ($body -match '(?i)\b(kick|ban|cheat|exploit|violation|mismatch|illegal|reject|fail)') {
                    Add-Signature $acDict ($tag + ': ' + (Get-WarningSignature $body)) $body $currentMap
                }
            }
            '^ScriptLog$' {
                # NPLoader emits: [NPLoaderv24] Player Join: <name> (<ip>:<port>) - pairs name<->ip:port.
                if ($body -match 'Player Join:\s+(.+?)\s+\((\d{1,3}(?:\.\d{1,3}){3}):(\d+)\)') {
                    $playerByKey[("{0}|{1}:{2}" -f $sessions.Count, $matches[2], $matches[3])] = $matches[1]
                }
            }
            '^NetComeGo$' {
                if ($body -match '^Open\s+\S+\s+(\d{1,2}/\d{1,2}/\d{2,4}\s+\d{2}:\d{2}:\d{2})\s+(\d{1,3}(?:\.\d{1,3}){3}):(\d+)') {
                    $netOpens++
                    $null = $ipSet.Add($matches[2])
                    $openTs = & $parseTs $matches[1]
                    $opens.Add([pscustomobject]@{ Index = $opens.Count; TS = $openTs; IP = $matches[2]; Key = ("{0}|{1}:{2}" -f $sessions.Count, $matches[2], $matches[3]); Session = $cur })
                    if ($cur -and $openTs -and (-not $cur.LastOpen -or $openTs -gt $cur.LastOpen)) { $cur.LastOpen = $openTs }
                }
                elseif ($body -match '^Close\s+TcpipConnection(\d+)\s+(\d{1,2}/\d{1,2}/\d{2,4}\s+\d{2}:\d{2}:\d{2})') {
                    $netCloses++
                    $closeIdx = $idxBase + [int]$matches[1]
                    $closeTs  = & $parseTs $matches[2]
                    $closesByIdx[$closeIdx] = $closeTs
                    if ($cur -and $closeTs -and (-not $cur.LastClose -or $closeTs -gt $cur.LastClose)) { $cur.LastClose = $closeTs }
                }
                elseif ($body -match '^Open') { $netOpens++; if ($body -match '(\d{1,3}(?:\.\d{1,3}){3}):\d+') { $null = $ipSet.Add($matches[1]) } }
                elseif ($body -match '^Close') { $netCloses++ }
            }
        }

        # Log coverage window (independent of tag; any recognised timestamp counts)
        if ($body -match '\d{2}:\d{2}:\d{2}') {
            $ts = & $parseAnyTs $body
            if ($ts) {
                if (-not $firstTs -or $ts -lt $firstTs) { $firstTs = $ts }
                if (-not $lastTs  -or $ts -gt $lastTs)  { $lastTs  = $ts }
                if ($cur) {
                    if (-not $cur.First -or $ts -lt $cur.First) { $cur.First = $ts }
                    if (-not $cur.Last  -or $ts -gt $cur.Last)  { $cur.Last  = $ts }
                }
            }
        }

        # Cross-tag detectors (independent of tag)
        if ($body -match '(?i)(assertion failed|appError|Critical:|=== Critical|\bFatal\b|General protection fault|Runaway loop|Failed to enter)') {
            Add-Signature $errDict (Get-WarningSignature $body) $body $currentMap
            if ($cur) { $cur.Errors++ }
        }
        if ($body -match '(?i)(version mismatch|package mismatch|wrong version|failed to load package|guid mismatch)') {
            Add-Signature $pkgDict (Get-WarningSignature $body) $body $currentMap
        }
        # Verbatim failed-to-load offenders: keep the real package/object name (NOT '<x>')
        # and count identical messages. Anchored '"' excludes ScriptLog '...so load...' fallbacks.
        if ($body -match '^Failed to load "') {
            $flMsg = ($body -replace '\s+', ' ').Trim()
            Add-Signature $failLoadDict $flMsg $flMsg $currentMap
        }
        if ($body -match '(?i)\b(timeout|timed out)\b') { $timeouts++ }
        if ($body -match '(?i)\b(connection failed|net error|disconnect)\b') { $disconnects++ }

        # Mutators from command line
        if ($commandLine -and $mutators.Count -eq 0 -and $commandLine -match '(?i)mutator=([^\s?]+)') {
            foreach ($m in ($matches[1] -split ',')) { if ($m) { $mutators.Add($m.Trim()) } }
        }
    }

    $topSig = {
        param($dict)
        @($dict.Values | Sort-Object -Property Count -Descending | Select-Object -First $TopN)
    }

    # --- Per-map issue aggregation (Feature 2): sum each signature's Maps counts. ---
    $mapIssues = @{}   # map -> [pscustomobject]{ Map; Warnings; ScriptWarnings; Errors }
    $bumpMap = {
        param($dict, $field)
        foreach ($sigObj in $dict.Values) {
            foreach ($mk in $sigObj.Maps.Keys) {
                if (-not $mapIssues.ContainsKey($mk)) {
                    $mapIssues[$mk] = [pscustomobject]@{ Map = $mk; Warnings = 0; ScriptWarnings = 0; Errors = 0 }
                }
                $mapIssues[$mk].$field += $sigObj.Maps[$mk]
            }
        }
    }
    & $bumpMap $warnDict 'Warnings'
    & $bumpMap $swDict   'ScriptWarnings'
    & $bumpMap $errDict  'Errors'
    $mapIssuesList = @($mapIssues.Values | Sort-Object -Property @{ Expression = { $_.Warnings + $_.ScriptWarnings + $_.Errors } } -Descending)

    # --- Connection pairing + player analytics (Feature 3). ---
    $endFallback = $null
    if ($closesByIdx.Count -gt 0) { $endFallback = ($closesByIdx.Values | Where-Object { $_ } | Measure-Object -Maximum).Maximum }
    if (-not $endFallback -and $opens.Count -gt 0) { $endFallback = ($opens | Where-Object { $_.TS } | ForEach-Object TS | Measure-Object -Maximum).Maximum }

    $playerAgg    = @{}
    $concEvents   = [System.Collections.Generic.List[object]]::new()
    $playerSessions = 0
    foreach ($o in $opens) {
        $name = $playerByKey[$o.Key]
        if (-not $name) { continue }                 # only named player sessions
        $playerSessions++
        # A connection still open when its session's log stops ends with THAT session,
        # never at the end of a later one.
        $endTs = if ($closesByIdx.ContainsKey($o.Index)) { $closesByIdx[$o.Index] }
                 elseif ($o.Session -and $o.Session.LastClose) { $o.Session.LastClose }
                 elseif ($o.Session -and $o.Session.LastOpen)  { $o.Session.LastOpen }
                 else { $endFallback }
        if ($o.Session) { $null = $o.Session.Players.Add($name) }
        $dur = if ($o.TS -and $endTs -and $endTs -ge $o.TS) { ($endTs - $o.TS).TotalSeconds } else { $null }
        if (-not $playerAgg.ContainsKey($name)) {
            $playerAgg[$name] = [pscustomobject]@{ Name = $name; Joins = 0; TotalSec = 0.0; First = $o.TS; IPs = [System.Collections.Generic.HashSet[string]]::new() }
        }
        $a = $playerAgg[$name]
        $a.Joins++
        if ($null -ne $dur) { $a.TotalSec += $dur }
        if ($o.TS -and (-not $a.First -or $o.TS -lt $a.First)) { $a.First = $o.TS }
        $null = $a.IPs.Add($o.IP)
        if ($o.TS)  { $concEvents.Add([pscustomobject]@{ TS = $o.TS;  D = 1 }) }
        if ($endTs) { $concEvents.Add([pscustomobject]@{ TS = $endTs; D = -1 }) }
    }

    # Peak concurrent players from +1/-1 event timeline.
    $peak = 0; $run = 0
    foreach ($e in ($concEvents | Sort-Object @{ Expression = { $_.TS } }, @{ Expression = { $_.D } })) {
        $run += $e.D; if ($run -gt $peak) { $peak = $run }
    }

    $players = @(
        $playerAgg.Values | Sort-Object -Property @{ Expression = 'Joins'; Descending = $true }, @{ Expression = 'TotalSec'; Descending = $true } |
        ForEach-Object {
            [pscustomobject]@{
                Name    = $_.Name
                Joins   = $_.Joins
                IPs     = $_.IPs.Count
                First   = $_.First
                AvgSec  = if ($_.Joins -gt 0) { [math]::Round($_.TotalSec / $_.Joins) } else { 0 }
                TotalSec= [math]::Round($_.TotalSec)
            }
        }
    )

    $spanText = if ($firstTs -and $lastTs) {
        $d = $lastTs - $firstTs
        if ($d.TotalHours -ge 1) { '{0}h {1}m' -f [int]$d.TotalHours, $d.Minutes } else { '{0}m' -f [int]$d.TotalMinutes }
    } else { '' }

    [pscustomobject]@{
        LogPaths       = @($Path)
        Sessions       = @($sessions)
        LineCount      = $lineCount
        FirstEntry     = $firstTs
        LastEntry      = $lastTs
        FirstEntryText = if ($firstTs) { $firstTs.ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
        LastEntryText  = if ($lastTs)  { $lastTs.ToString('yyyy-MM-dd HH:mm:ss') }  else { '' }
        SpanText       = $spanText
        EngineVersion  = if ($rev) { "$engineVersion$rev" } else { $engineVersion }
        CommandLine    = $commandLine
        BaseDir        = $baseDir
        LogOpen        = $logOpen
        LogClosed      = $logClosed
        Restarts       = $restarts
        Maps           = @($maps)
        MapRounds      = $mapRounds
        Mutators       = @($mutators)
        ServerPackages = @($serverPackages)
        TagHistogram   = $tagHist
        Warnings       = & $topSig $warnDict
        FailedLoads    = @($failLoadDict.Values | Sort-Object -Property Count -Descending)   # all offenders, uncapped
        ScriptWarnings = & $topSig $swDict
        Errors         = & $topSig $errDict
        AntiCheat      = & $topSig $acDict
        PackageIssues  = & $topSig $pkgDict
        WarningTotal   = ($warnDict.Values  | Measure-Object -Property Count -Sum).Sum
        SWTotal        = ($swDict.Values    | Measure-Object -Property Count -Sum).Sum
        ErrorTotal     = ($errDict.Values   | Measure-Object -Property Count -Sum).Sum
        MapIssues      = $mapIssuesList
        Players        = $players
        NetStats       = @(Get-NetStatSummary $netStats)
        Network       = [pscustomobject]@{
            Opens = $netOpens; Closes = $netCloses; UniqueIPs = $ipSet.Count
            Disconnects = $disconnects; Timeouts = $timeouts
            PlayerSessions = $playerSessions; UniquePlayers = $players.Count; PeakConcurrent = $peak
        }
    }
}

# ========================================================================== #
#  Step 2.5 - Trend / history (Feature 1)                                     #
# ========================================================================== #

function Get-DigestSignatureMap {
    # Flatten the digest's top-N buckets into a "bucket|signature" -> count map.
    param($Digest)
    $m = [ordered]@{}
    # @($null) is a one-element array, so an empty bucket would otherwise store "sw|" -> 0.
    $add = { param($bucket, $list) foreach ($s in @($list)) { if ($s -and $s.Signature) { $m["$bucket|$($s.Signature)"] = [int]$s.Count } } }
    & $add 'err'  $Digest.Errors
    & $add 'sw'   $Digest.ScriptWarnings
    & $add 'warn' $Digest.Warnings
    & $add 'ac'   $Digest.AntiCheat
    & $add 'pkg'  $Digest.PackageIssues
    return $m
}

function Get-Trend {
    <#
        Loads State\digest-history.json, compares the current digest to the most
        recent PRIOR-dated entry, and returns deltas + brand-new signatures
        (never seen in any prior entry) + resolved signatures.
    #>
    param($Digest, [string]$HistoryPath, [datetime]$ReportDate)

    $curSigs = Get-DigestSignatureMap $Digest
    $curDateStr = $ReportDate.ToString('yyyy-MM-dd')

    $history = @()
    if (Test-Path $HistoryPath) {
        try { $history = @(Get-Content $HistoryPath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { $history = @() }
    }

    # Union of all signatures seen in EARLIER-dated entries -> for NEW detection.
    # Must be -lt, not -ne: re-running an older day (back-fill) would otherwise take its
    # baseline from a LATER report and treat that day's signatures as already seen, so
    # nothing was ever NEW and the dashboard read "Delta vs <a later date>" (found 2026-11-09
    # re-running 2026-11-07, which compared itself against 2026-11-08).
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    $prior = @($history | Where-Object { $_.date -lt $curDateStr })
    foreach ($h in $prior) {
        if ($h.signatures) { foreach ($p in $h.signatures.PSObject.Properties) { $null = $seen.Add($p.Name) } }
    }
    $prev = $prior | Sort-Object date | Select-Object -Last 1

    $newSigs = @($curSigs.Keys | Where-Object { -not $seen.Contains($_) })
    $resolved = @()
    if ($prev -and $prev.signatures) {
        # Skip empty keys ("sw|") already stored in older history entries.
        # Also skip IG+ JITTER/DET summary lines: older history stored them as anti-cheat
        # signatures; they are aggregated separately now, so they never "resolve".
        foreach ($p in $prev.signatures.PSObject.Properties) { if ($p.Name -notmatch '\|$' -and $p.Name -notmatch '\[(JITTER|DET)-SUMMARY\]' -and -not $curSigs.Contains($p.Name)) { $resolved += $p.Name } }
    }

    $delta = {
        param($cur, $prevVal)
        if ($null -eq $prevVal) { return $null }
        return ([int]$cur - [int]$prevVal)
    }

    [pscustomobject]@{
        HasHistory  = [bool]$prev
        PrevDate    = if ($prev) { [string]$prev.date } else { '' }
        Deltas      = [pscustomobject]@{
            Warnings       = if ($prev) { & $delta $Digest.WarningTotal $prev.warningTotal } else { $null }
            ScriptWarnings = if ($prev) { & $delta $Digest.SWTotal      $prev.swTotal }      else { $null }
            Errors         = if ($prev) { & $delta $Digest.ErrorTotal   $prev.errorTotal }   else { $null }
            UniqueIPs      = if ($prev) { & $delta $Digest.Network.UniqueIPs $prev.uniqueIPs } else { $null }
            PlayerSessions = if ($prev) { & $delta $Digest.Network.PlayerSessions $prev.playerSessions } else { $null }
        }
        NewSignatures      = $newSigs
        ResolvedSignatures = $resolved
        CurrentSignatures  = $curSigs
    }
}

function Save-DigestHistory {
    param($Digest, $Trend, [string]$HistoryPath, [datetime]$ReportDate, [int]$MaxEntries = 90)

    $history = @()
    if (Test-Path $HistoryPath) {
        try { $history = @(Get-Content $HistoryPath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { $history = @() }
    }
    $curDateStr = $ReportDate.ToString('yyyy-MM-dd')
    $history = @($history | Where-Object { $_.date -ne $curDateStr })   # replace same-date entry

    $sigObj = [pscustomobject]@{}
    foreach ($k in $Trend.CurrentSignatures.Keys) {
        Add-Member -InputObject $sigObj -NotePropertyName $k -NotePropertyValue $Trend.CurrentSignatures[$k] -Force
    }

    $entry = [pscustomobject]@{
        date           = $curDateStr
        warningTotal   = [int]$Digest.WarningTotal
        swTotal        = [int]$Digest.SWTotal
        errorTotal     = [int]$Digest.ErrorTotal
        restarts       = [int]$Digest.Restarts
        uniqueIPs      = [int]$Digest.Network.UniqueIPs
        playerSessions = [int]$Digest.Network.PlayerSessions
        peakConcurrent = [int]$Digest.Network.PeakConcurrent
        signatures     = $sigObj
    }
    $history += $entry
    $history = @($history | Sort-Object date | Select-Object -Last $MaxEntries)
    $history | ConvertTo-Json -Depth 6 | Set-Content -Path $HistoryPath -Encoding UTF8
}

# ========================================================================== #
#  Step 3 - Claude API analysis                                               #
# ========================================================================== #

function ConvertTo-DigestText {
    param($Digest, $Trend)
    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.AppendLine("ENGINE: $($Digest.EngineVersion)")
    $null = $sb.AppendLine("SESSION OPEN: $($Digest.LogOpen)   CLOSED: $($Digest.LogClosed)   RESTARTS(open-events): $($Digest.Restarts)")
    $null = $sb.AppendLine("LOG COVERS: $($Digest.FirstEntryText) -> $($Digest.LastEntryText)  ($($Digest.SpanText))")
    if (@($Digest.Sessions).Count -gt 1) {
        $null = $sb.AppendLine("SESSIONS IN THIS REPORT ($(@($Digest.Sessions).Count) server starts, totals below are combined):")
        foreach ($s in $Digest.Sessions) {
            $null = $sb.AppendLine(("  opened {0}  last entry {1}  players={2} maps={3} hardErrors={4} warnings={5} scriptWarnings={6}" -f $s.First, $s.Last, $s.Players.Count, $s.Maps.Count, $s.Errors, $s.Warnings, $s.ScriptWarnings))
        }
    }
    foreach ($e in @($Digest.Shutdowns | Where-Object IsCrash)) {
        $null = $sb.AppendLine("SERVER CRASH (down by $($e.DownBy)): $($e.Reason)")
    }
    $null = $sb.AppendLine("COMMAND LINE: $($Digest.CommandLine)")
    $null = $sb.AppendLine("MAPS PLAYED ($($Digest.Maps.Count)): $($Digest.Maps -join ', ')")
    $null = $sb.AppendLine("MUTATORS: $($Digest.Mutators -join ', ')")
    $null = $sb.AppendLine("SERVER PACKAGES: $($Digest.ServerPackages -join ', ')")
    $n = $Digest.Network
    $null = $sb.AppendLine("NETWORK: connectionOpens=$($n.Opens) closes=$($n.Closes) uniqueIPs=$($n.UniqueIPs) playerConnects=$($n.PlayerSessions) uniquePlayers=$($n.UniquePlayers) mapRounds=$($Digest.MapRounds) peakConcurrentPlayers=$($n.PeakConcurrent) disconnect-lines=$($n.Disconnects) timeout-lines=$($n.Timeouts)")
    $null = $sb.AppendLine("(NOTE: playerConnects counts every (re)join including UT map-travel reconnects, so it scales with mapRounds; peakConcurrentPlayers and uniquePlayers are the true population measures.)")
    $null = $sb.AppendLine("TOTALS: warnings=$($Digest.WarningTotal) scriptWarnings=$($Digest.SWTotal) hardErrors=$($Digest.ErrorTotal)")
    $null = $sb.AppendLine("TAG HISTOGRAM: " + (($Digest.TagHistogram.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '))

    # Per-map issue attribution (Feature 2).
    if (@($Digest.MapIssues).Count -gt 0) {
        $null = $sb.AppendLine("")
        $null = $sb.AppendLine("ISSUES BY MAP (warnings/scriptWarnings/errors):")
        foreach ($m in $Digest.MapIssues) {
            $null = $sb.AppendLine(("  {0}: W={1} SW={2} E={3}" -f $m.Map, $m.Warnings, $m.ScriptWarnings, $m.Errors))
        }
    }

    # Trend context (Feature 1) so the model can comment on what changed.
    if ($Trend -and $Trend.HasHistory) {
        $d = $Trend.Deltas
        $fmtD = { param($v) if ($null -eq $v) { 'n/a' } elseif ($v -ge 0) { "+$v" } else { "$v" } }
        $null = $sb.AppendLine("")
        $null = $sb.AppendLine("TREND vs previous run ($($Trend.PrevDate)): warnings=$(& $fmtD $d.Warnings) scriptWarnings=$(& $fmtD $d.ScriptWarnings) hardErrors=$(& $fmtD $d.Errors) uniqueIPs=$(& $fmtD $d.UniqueIPs) playerSessions=$(& $fmtD $d.PlayerSessions)")
        if (@($Trend.NewSignatures).Count -gt 0) {
            $null = $sb.AppendLine("NEW SIGNATURES this run (not seen before): " + ((@($Trend.NewSignatures) | Select-Object -First 20) -join ' ; '))
        } else {
            $null = $sb.AppendLine("NEW SIGNATURES this run: none")
        }
    }

    $emit = {
        param($title, $list)
        $null = $sb.AppendLine("")
        $null = $sb.AppendLine("$title (unique signatures x count):")
        if (@($list).Count -eq 0) { $null = $sb.AppendLine("  (none)") }
        foreach ($s in $list) {
            $mapTop = ''
            if ($s.PSObject.Properties['Maps'] -and $s.Maps.Count -gt 0) {
                $mk = ($s.Maps.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1)
                $mapTop = "  {on $($mk.Key)}"
            }
            $null = $sb.AppendLine(("  [{0,4}x] {1}{2}" -f $s.Count, $s.Signature, $mapTop))
        }
    }
    & $emit 'HARD ERRORS'                 $Digest.Errors
    & $emit 'SCRIPT WARNINGS (AccessedNone etc.)' $Digest.ScriptWarnings
    & $emit 'WARNINGS'                    $Digest.Warnings
    & $emit 'ANTI-CHEAT / INTEGRITY'      $Digest.AntiCheat

    # IG+ JITTER/DET: one line, flagged players only - the per-player table stays out of the prompt.
    $ns = @($Digest.NetStats)
    if ($ns.Count -gt 0) {
        $flagged = @($ns | Where-Object { $_.Flags.Count -gt 0 })
        $null = $sb.AppendLine("")
        $null = $sb.AppendLine("IGPLUS NET/DETECTION SUMMARIES: $($ns.Count) players summarised, $($flagged.Count) flagged" +
            $(if ($flagged.Count -gt 0) { ': ' + (($flagged | ForEach-Object { '{0} [{1}] ping~{2:0}' -f (($_.Name -replace '[^\w\-\+\.\{\}\(\)]', '_') -replace '^(.{24}).+$', '$1'),($_.Flags -join '; '), $_.Ping }) -join ' | ') } else { '' }))
    }
    & $emit 'PACKAGE / VERSION'           $Digest.PackageIssues
    return $sb.ToString()
}

function Invoke-ServerLogAnalysis {
    param(
        [Parameter(Mandatory)] $Digest,
        [Parameter(Mandatory)] [string] $ApiKey,
        [AllowNull()] $Trend,
        [string] $Model     = 'claude-sonnet-4-6',
        [int]    $MaxTokens = 8192
    )

    $digestText = ConvertTo-DigestText $Digest $Trend

    $systemPrompt = @"
You are a senior Unreal Tournament 1999 (UT99, v469/469e) dedicated-server administrator
and UnrealScript engineer. You are reviewing a DIGEST of a server log from an FMJ
all-weapons DeathMatch server running OldUnreal 469e with InstaGibPlus (IG+), ACE
anti-cheat, Nexgen, and related mutators.

The digest already contains deduplicated issue signatures with occurrence counts, a tag
histogram, session facts, and network counters. Your job: interpret it for the admin.

For EACH distinct problem, anomaly, or noteworthy pattern, produce a finding with:
- severity: one of Critical, High, Medium, Low
- category: short label (e.g. "Script Error", "Missing Content", "Network", "Anti-Cheat",
  "Map Issue", "Config", "Performance")
- title: concise problem statement
- evidence: the signature(s)/counts it is based on
- count: total occurrences (int, 0 if unknown)
- root_cause: the most likely underlying cause, in UT99/OldUnreal terms
- solution: a concrete, actionable fix the admin can apply

Guidance specific to this stack:
- "Accessed None" ScriptWarnings are usually benign per-frame null-deref noise from a
  specific mutator/class; identify the offending package.class.function and say whether it
  is cosmetic or a real bug, and how to reduce it.
- "Failed to load Texture/Object not found" for skins are missing client/player content
  (custom skins) - harmless to the server but note them.
- Broken movers / FixUpMoversBoundingBox are map-authoring issues in specific maps. The
  digest includes ISSUES BY MAP and a {on <map>} tag per signature - name the specific
  offending map(s) in your finding when the attribution is available.
- Interpret network counters for connection stability. Note the distinction between raw
  connectionOpens (includes server-browser pings) and playerSessions (actual joined players);
  comment on peakConcurrentPlayers and any reconnect churn.
- Flag any genuine anti-cheat/integrity events (ACE/IG+ kicks, mismatches) as High+.
- IGPLUS NET/DETECTION flags are outliers in IG+'s per-player netcode diagnostics (source:
  IG+ next-netcode bbPlayer.uc), not anti-cheat output and not proof of cheating.
  JITTER measures how a player's moves arrive: lateness is relative to that player's own best
  arrival of the last 3-4 s (not ping); longMoves are client frame hitches; lostMoves are moves
  that never arrived. The "timing", "late max", "freeze" and plain "gaps>100ms" flags are
  connection quality: do NOT create a finding for them; at most mention them in
  network_assessment. DET counters count client/server disagreements in IG+'s predicted
  translocator, weapon fire and hit feedback; the server's result always wins.
  eyeRefused = shots whose client-reported eye height was more than 24 units from the server's,
  so the server used its own (IG+ designed this check against lying clients).
  Raise a finding only for "gaps>100ms ... low-loss" (moves arriving late in clumps but not
  lost, the lag-switch pattern), a "DET <counter>" or an "eyeDiff max" flag. Rate it Medium at most and
  advise checking ACE logs and a demo. Do not attribute meanings to counters beyond these.
- If a TREND section is present, comment on notable changes vs the previous run and call out
  any NEW SIGNATURES explicitly (a brand-new error type after an update deserves attention).
- The server writes its log to disk in 16 KB blocks and restarts do not flush the last block,
  so a session's last entry is NOT when it ended. A short session, or one with no players, is
  NOT evidence of a crash or failed startup: only report a crash when HARD ERRORS show one.
- A digest can combine several sessions from one day. The admin restarts the server to test
  mods and maps, so sessions with no players are usually testing or idle time. Issues in them
  still count as findings, but do not treat frequent restarts as a problem on their own.
- Do NOT invent problems that are not supported by the digest. If the log is healthy, say so.

Rate overall severity conservatively. Order findings most-severe first.

Output ONLY a single JSON object, no prose, no markdown fences. Schema:
{
  "summary": "3-5 sentence plain-English overview of server health this session",
  "overall_status": "Healthy | Minor Issues | Needs Attention | Critical",
  "findings": [
    {"severity":"Medium","category":"Script Error","title":"...","evidence":"...",
     "count":0,"root_cause":"...","solution":"..."}
  ],
  "network_assessment": "1-3 sentences on connection stability",
  "anticheat_assessment": "1-3 sentences on ACE/IG+/integrity",
  "recommendations": ["actionable item", "actionable item"]
}
If a section has nothing, use an empty array or a short 'nothing notable' string.
"@

    $userPrompt = "Analyze this UT99 server-log digest and return only the JSON.`n`n$digestText"

    $body = @{
        model      = $Model
        max_tokens = $MaxTokens
        system     = $systemPrompt
        messages   = @(@{ role = 'user'; content = $userPrompt })
    } | ConvertTo-Json -Depth 12 -Compress

    Write-RunLog INFO ("Calling Anthropic API ({0})..." -f $Model)

    $headers = @{ 'x-api-key' = $ApiKey; 'anthropic-version' = '2023-06-01' }
    $response = Invoke-RestMethod -Uri 'https://api.anthropic.com/v1/messages' `
        -Method Post -Headers $headers -Body $body -ContentType 'application/json; charset=utf-8'

    $text = $response.content[0].text
    $text = $text -replace '(?s)^\s*```(?:json)?\s*', '' -replace '(?s)\s*```\s*$', ''
    try {
        return ($text | ConvertFrom-Json)
    } catch {
        Write-RunLog ERROR "Failed to parse Claude response as JSON. Raw text saved to State."
        $rawPath = Join-Path $StateFolder ("api-raw-{0}.txt" -f (Get-Date -Format 'yyyy-MM-dd-HHmmss'))
        Set-Content -Path $rawPath -Value $text -Encoding UTF8
        throw
    }
}

# ========================================================================== #
#  Step 4 - Obsidian markdown report                                          #
# ========================================================================== #

# Obsidian parses a bare <x> / <n> / <map> outside code as an HTML tag, and one of those in a
# Findings callout (the AI echoes the digest's signature placeholders) stopped markdown rendering
# for the rest of the report (first seen in the 2026-11-14 report). Swap the angle brackets for the
# look-alike single quotation marks outside backtick spans, so no placeholder can open a tag.
function Protect-MdAngleBrackets { param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $lines = $Text -split "`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].IndexOf('<') -lt 0) { continue }
        $parts = [regex]::Split($lines[$i], '(`[^`]*`)')
        for ($j = 0; $j -lt $parts.Count; $j += 2) {   # even entries are outside code spans
            $parts[$j] = [regex]::Replace($parts[$j], '<(?=[A-Za-z/])([^<>]*)>', ([string][char]0x2039 + '$1' + [char]0x203A))
        }
        $lines[$i] = $parts -join ''
    }
    return ($lines -join "`n")
}

function Format-MdCell { param([string]$Text)
    if ($null -eq $Text) { return '' }
    return ($Text -replace '\r?\n', ' ' -replace '\|', '¦').Trim()
}

# Builds a markdown table whose raw source is column-aligned: every cell (header, separator and
# body) is padded to the widest entry in its column, so the .md reads as a table in a plain-text
# view (VS Code raw, git diff) and not only through a markdown renderer.
#   -Headers  column titles
#   -Aligns   one of 'L' / 'R' per column ('R' right-pads the separator with ':' => right-aligned)
#   -Rows     array of row arrays; cells are strings, already passed through Format-MdCell
# Returns the finished block, one line per row, each terminated by `n.
function Format-MdTable { param(
        [Parameter(Mandatory)] [string[]] $Headers,
        [Parameter(Mandatory)] [string[]] $Aligns,
        [AllowEmptyCollection()] [array] $Rows
    )
    $nl = "`n"
    # A row-building foreach that emits exactly ONE ,@(...) row arrives here already unrolled, as a
    # flat string[] of that row's cells rather than an array containing one row array. Without this
    # guard a single-row table renders one row per cell, split character by character.
    if ($Rows.Count -gt 0 -and $Rows[0] -isnot [System.Array]) { $Rows = @(,$Rows) }
    $widths = for ($i = 0; $i -lt $Headers.Count; $i++) {
        # Floor of 3: a markdown separator needs at least '---', so a narrower column would
        # leave the separator wider than the cells and break the rectangle.
        $max = [Math]::Max(3, $Headers[$i].Length)
        foreach ($r in $Rows) { if ([string]$r[$i] -and ([string]$r[$i]).Length -gt $max) { $max = ([string]$r[$i]).Length } }
        $max
    }
    $pad = { param($text, $width, $align) $t = [string]$text; if ($align -eq 'R') { $t.PadLeft($width) } else { $t.PadRight($width) } }
    $out = New-Object System.Text.StringBuilder
    $headerCells = for ($i = 0; $i -lt $Headers.Count; $i++) { & $pad $Headers[$i] $widths[$i] $Aligns[$i] }
    $null = $out.Append('| ' + ($headerCells -join ' | ') + ' |' + $nl)
    # Separator cells are padded exactly like the data cells (same '| ' ... ' |' framing), so the
    # whole block is rectangular in raw view instead of the separator line stopping short.
    $sepCells = for ($i = 0; $i -lt $Headers.Count; $i++) {
        $dashes = '-' * $widths[$i]
        if ($Aligns[$i] -eq 'R') { $dashes.Substring(0, $dashes.Length - 1) + ':' } else { $dashes }
    }
    $null = $out.Append('| ' + ($sepCells -join ' | ') + ' |' + $nl)
    foreach ($r in $Rows) {
        $cells = for ($i = 0; $i -lt $Headers.Count; $i++) { & $pad $r[$i] $widths[$i] $Aligns[$i] }
        $null = $out.Append('| ' + ($cells -join ' | ') + ' |' + $nl)
    }
    return $out.ToString()
}

function New-ServerLogReport {
    param(
        [Parameter(Mandatory)] $Analysis,
        [Parameter(Mandatory)] $Digest,
        [Parameter(Mandatory)] [datetime] $ReportDate,
        [Parameter(Mandatory)] [string] $OutPath,
        [AllowNull()] $Trend
    )

    $sevOrder = @{ Critical = 0; High = 1; Medium = 2; Low = 3 }
    $sevCallout = @{ Critical = 'danger'; High = 'bug'; Medium = 'warning'; Low = 'note' }

    # Render a trend delta as a compact arrow suffix, e.g. "  (▲ +12 vs 08-01)".
    $deltaTag = {
        param($v)
        if ($null -eq $v) { return '' }
        $iv = [int]$v
        if ($iv -gt 0)     { return " (▲ +$iv)" }
        elseif ($iv -lt 0) { return " (▼ $iv)" }
        else               { return ' (– 0)' }
    }

    $sb = [System.Text.StringBuilder]::new()
    $A = "`n"

    # --- YAML frontmatter ---
    $status = if ($Analysis.overall_status) { $Analysis.overall_status } else { 'Unknown' }
    $null = $sb.Append('---'+$A)
    $null = $sb.Append('title: "FMJ Server Log Analysis ' + $ReportDate.ToString('yyyy-MM-dd') + '"'+$A)
    $null = $sb.Append('server: FMJ'+$A)
    $null = $sb.Append('date: ' + $ReportDate.ToString('yyyy-MM-dd') + $A)
    $null = $sb.Append('engine: "' + $Digest.EngineVersion + '"'+$A)
    $null = $sb.Append('source_log: "' + (($Digest.LogPaths | ForEach-Object { Split-Path $_ -Leaf }) -join ', ') + '"'+$A)
    $null = $sb.Append('log_first_entry: "' + $Digest.FirstEntryText + '"'+$A)
    $null = $sb.Append('log_last_entry: "' + $Digest.LastEntryText + '"'+$A)
    $null = $sb.Append('generated: ' + (Get-Date).ToString('yyyy-MM-dd HH:mm') + $A)
    $null = $sb.Append('overall_status: "' + $status + '"'+$A)
    $null = $sb.Append('tags: [ut99, server-log, fmj]'+$A)
    $null = $sb.Append('---'+$A+$A)

    $null = $sb.Append('# FMJ Server Log Analysis — ' + $ReportDate.ToString('dddd, dd MMMM yyyy') + $A+$A)

    # No '**Log covers:**' line here: the coverage window is already carried by the
    # log_first_entry / log_last_entry frontmatter and by the First/Last/Log covers rows in the
    # Health Dashboard below, so a third copy under the H1 was redundant. FirstEntry/LastEntry/
    # SpanText are still collected and still rendered in those two places.

    # --- Executive summary callout ---
    $statusCallout = switch ($status) {
        'Healthy'        { 'success' }
        'Minor Issues'   { 'info' }
        'Needs Attention'{ 'warning' }
        'Critical'       { 'danger' }
        default          { 'info' }
    }
    $summary = if ($Analysis.summary) { $Analysis.summary } else { '(no summary)' }
    $null = $sb.Append('> [!' + $statusCallout + '] Overall status: ' + $status + $A)
    foreach ($ln in ($summary -split '\r?\n')) { $null = $sb.Append('> ' + $ln + $A) }
    $null = $sb.Append($A)

    # --- Sessions (only when this report merges more than one) ---
    if (@($Digest.Sessions).Count -gt 1) {
        $null = $sb.Append('## Sessions'+$A+$A)
        $sessionRows = foreach ($s in $Digest.Sessions) {
            $len = if ($s.First -and $s.Last) {
                $d = $s.Last - $s.First
                if ($d.TotalHours -ge 1) { '{0}h {1}m' -f [math]::Floor($d.TotalHours), $d.Minutes } else { '{0}m' -f [math]::Floor($d.TotalMinutes) }
            } else { '' }
            ,@(
                $(if ($s.First) { $s.First.ToString('MM-dd HH:mm') } else { '' })
                $(if ($s.Last)  { $s.Last.ToString('MM-dd HH:mm') }  else { '' })
                $len, [string]$s.Players.Count, [string]$s.Maps.Count, [string]$s.Errors, [string]$s.Warnings, [string]$s.ScriptWarnings
                $(if ($s.Players.Count -eq 0) { 'No players' } else { '' })
            )
        }
        $null = $sb.Append((Format-MdTable -Headers @('Opened','Last entry','Length','Players','Maps','Hard errors','Warnings','Script warnings','Note') -Aligns @('L','L','R','R','R','R','R','R','L') -Rows $sessionRows))
        $null = $sb.Append($A)
    }

    # --- Shutdowns ---
    $null = $sb.Append('## Shutdowns'+$A+$A)
    if (@($Digest.Shutdowns).Count -eq 0) {
        $null = $sb.Append('No shutdowns on record for this day.'+$A+$A)
    } else {
        $fmtWhen = { param($t) if ($t) { $t.ToString('MM-dd HH:mm') } else { '' } }
        $shutRows = foreach ($e in $Digest.Shutdowns) {
            ,@((& $fmtWhen $e.DownBy), (& $fmtWhen $e.LastActivity), (Format-MdCell $e.Reason))
        }
        $null = $sb.Append((Format-MdTable -Headers @('Down by','Last log activity','Reason') -Aligns @('L','L','L') -Rows $shutRows))
        $null = $sb.Append($A)
        $null = $sb.Append('> [!note] "Down by" is the next server start, or the exact time when the server closed its own log. "No reason logged" means no shutdown reason was recorded, which is normal when the server is stopped from outside the game (NFO restart or control panel). **"Last log activity" is expected to read early and is not downtime:** UT99 buffers its log in ~16 KB blocks and the final partial block is lost when the process is killed, so the last ~280 lines of every session never reach disk. The gap is wide when the server was idle (a quiet 16 KB can span ~40 minutes) and near zero when it was busy.'+$A+$A)
    }

    # --- Health dashboard ---
    $n = $Digest.Network
    $td = if ($Trend -and $Trend.HasHistory) { $Trend.Deltas } else { $null }
    $vsLabel = if ($td) { ' (Δ vs ' + $Trend.PrevDate + ')' } else { '' }
    $null = $sb.Append('## Health Dashboard'+$A+$A)
    # Coverage rows: only the duration is rendered here. The endpoints live in the
    # log_first_entry / log_last_entry frontmatter instead - 'Log session opened' was always the
    # same instant as the first entry (just a different format), so all three were one fact shown
    # three ways. LogOpen / FirstEntryText / LastEntryText are still collected and still feed the
    # frontmatter; only the dashboard rows are gone. ('Log session closed' was dropped earlier for
    # a different reason: rotated logs carry no 'Log file closed' marker, so it was always blank.)
    $dashRows = @(
        ,@('Log covers',                            (Format-MdCell $Digest.SpanText))
        ,@('Log lines',                             [string]$Digest.LineCount)
        ,@('Maps played',                           [string]$Digest.Maps.Count)
        ,@('Connection attempts (open / close)',    ('' + $n.Opens + ' / ' + $n.Closes))
        ,@('Player connects (incl. map reloads)',   ('' + $n.PlayerSessions + (& $deltaTag ($td ? $td.PlayerSessions : $null))))
        ,@('Unique players',                        [string]$n.UniquePlayers)
        ,@('Peak concurrent players',               [string]$n.PeakConcurrent)
        ,@('Unique client IPs',                     ('' + $n.UniqueIPs + (& $deltaTag ($td ? $td.UniqueIPs : $null))))
        ,@('Hard errors',                           ('' + ([int]$Digest.ErrorTotal) + (& $deltaTag ($td ? $td.Errors : $null))))
        ,@('Warnings',                              ('' + ([int]$Digest.WarningTotal) + (& $deltaTag ($td ? $td.Warnings : $null))))
        ,@('Script warnings (Accessed None etc.)',  ('' + ([int]$Digest.SWTotal) + (& $deltaTag ($td ? $td.ScriptWarnings : $null))))
    )
    $null = $sb.Append((Format-MdTable -Headers @('Metric', ('Value' + $vsLabel)) -Aligns @('L','L') -Rows $dashRows))
    $null = $sb.Append($A)

    # --- Changes since last run (Feature 1) ---
    $null = $sb.Append('## Changes Since Last Run'+$A+$A)
    if (-not ($Trend -and $Trend.HasHistory)) {
        $null = $sb.Append('> [!note] No prior run on record — this is the first analyzed session, so there is nothing to compare yet.'+$A+$A)
    } else {
        $newS = @($Trend.NewSignatures); $resS = @($Trend.ResolvedSignatures)
        if ($newS.Count -eq 0 -and $resS.Count -eq 0) {
            $null = $sb.Append('> [!success] No new or resolved issue signatures since **' + $Trend.PrevDate + '** — the issue profile is stable.'+$A+$A)
        }
        if ($newS.Count -gt 0) {
            $null = $sb.Append('> [!warning] **' + $newS.Count + ' new issue signature(s)** not seen in prior runs:'+$A)
            foreach ($s in $newS) { $null = $sb.Append('> - `' + (Format-MdCell $s) + '`'+$A) }
            $null = $sb.Append($A)
        }
        if ($resS.Count -gt 0) {
            $null = $sb.Append('> [!success] **' + $resS.Count + ' signature(s) resolved** since ' + $Trend.PrevDate + ' (present then, absent now):'+$A)
            foreach ($s in $resS) { $null = $sb.Append('> - `' + (Format-MdCell $s) + '`'+$A) }
            $null = $sb.Append($A)
        }
    }

    # --- Findings ---
    $null = $sb.Append('## Findings'+$A+$A)
    $findings = @($Analysis.findings)
    # Two suppression lists, applied identically and only here (Recommendations is untouched):
    # chronic maps, and topic fragments such as client-side skins. There is no structured per-
    # finding map/topic field, so matching is done on the finding's raw text; -notmatch is
    # case-insensitive.
    $suppressFragments = @(@($Config.SuppressedFindingsMaps) + @($Config.SuppressedFindingsPatterns)) |
        Where-Object { $_ }
    if ($suppressFragments.Count -gt 0) {
        $suppressPattern = ($suppressFragments) -join '|'
        $findings = @($findings | Where-Object {
            $text = "$($_.title) $($_.evidence) $($_.root_cause) $($_.solution)"
            $text -notmatch $suppressPattern
        })
    }
    if ($findings.Count -eq 0) {
        $null = $sb.Append('> [!success] No issues were flagged for this session.'+$A+$A)
    } else {
        $sorted = $findings | Sort-Object @{ Expression = { $so = $sevOrder[[string]$_.severity]; if ($null -eq $so) { 9 } else { $so } } }, @{ Expression = { -1 * [int]$_.count } }
        $i = 0
        foreach ($f in $sorted) {
            $i++
            $sev = [string]$f.severity
            $co  = $sevCallout[$sev]; if (-not $co) { $co = 'note' }
            $cat = if ($f.category) { " · $($f.category)" } else { '' }
            $cnt = if ([int]$f.count -gt 0) { " · ×$([int]$f.count)" } else { '' }
            $null = $sb.Append('### ' + $i + '. ' + $f.title + $A+$A)
            $null = $sb.Append('> [!' + $co + '] ' + $sev.ToUpper() + $cat + $cnt + $A)
            if ($f.evidence)   { $null = $sb.Append('> **Evidence:** ' + (Format-MdCell ([string]$f.evidence)) + $A) }
            if ($f.root_cause) { $null = $sb.Append('> **Root cause:** ' + (Format-MdCell ([string]$f.root_cause)) + $A) }
            $null = $sb.Append($A)
            if ($f.solution) {
                $null = $sb.Append('> [!tip] Proposed solution'+$A)
                foreach ($ln in ([string]$f.solution -split '\r?\n')) { $null = $sb.Append('> ' + $ln + $A) }
                $null = $sb.Append($A)
            }
        }
    }

    # --- Network & players ---
    $null = $sb.Append('## Players & Connections'+$A+$A)
    $null = $sb.Append('> [!info] ' + (Format-MdCell ([string]$Analysis.network_assessment)) + $A+$A)
    $null = $sb.Append('- Connection attempts (open / close): **' + $n.Opens + ' / ' + $n.Closes + '**  _(includes server-browser pings)_'+$A)
    $null = $sb.Append('- Player connects: **' + $n.PlayerSessions + '** across **' + $n.UniquePlayers + '** unique players over **' + $Digest.MapRounds + '** map rounds'+$A)
    $null = $sb.Append('- Peak concurrent players: **' + $n.PeakConcurrent + '**'+$A)
    $null = $sb.Append('- Unique client IPs: **' + $n.UniqueIPs + '**'+$A)
    $null = $sb.Append('- Timeout lines: **' + $n.Timeouts + '**, disconnect lines: **' + $n.Disconnects + '**'+$A+$A)
    $null = $sb.Append('> [!note] In UT99 each map change makes clients reconnect, so a **connect** counts every (re)join — a fresh connect on every map travel, plus any mid-game rejoins. A player present all evening therefore racks up many connects. "Total time" is the meaningful engagement measure; a high connect count with normal session length is healthy, not churn.'+$A+$A)

    $players = @($Digest.Players)
    if ($players.Count -gt 0) {
        $fmtDur = { param($sec) $s=[int]$sec; if ($s -ge 3600) { '{0}h{1:d2}m' -f [int]($s/3600), [int](($s%3600)/60) } elseif ($s -ge 60) { '{0}m{1:d2}s' -f [int]($s/60), ($s%60) } else { "${s}s" } }
        $colHeaders = @('Player','Connects','Avg session','Total time','IPs','First seen')
        $colAligns  = @('L','R','R','R','R','L')
        $rows = foreach ($p in ($players | Select-Object -First 30)) {
            $first = if ($p.First) { ([datetime]$p.First).ToString('HH:mm') } else { '' }
            ,@((Format-MdCell $p.Name), [string]$p.Joins, (& $fmtDur $p.AvgSec), (& $fmtDur $p.TotalSec), [string]$p.IPs, $first)
        }
        $null = $sb.Append((Format-MdTable -Headers $colHeaders -Aligns $colAligns -Rows @($rows)))
        $null = $sb.Append($A)
        # Real churn = many connects with consistently SHORT stays (rapid connect/drop),
        # not just a high connect count (that is normal map-travel over a long session).
        $churny = @($players | Where-Object { $_.Joins -ge 5 -and $_.AvgSec -lt 60 })
        if ($churny.Count -gt 0) {
            $null = $sb.Append('> [!warning] Possible connect/disconnect churn (many short sessions): ' + (($churny | ForEach-Object { '**' + (Format-MdCell $_.Name) + '** (' + $_.Joins + '× avg ' + (& $fmtDur $_.AvgSec) + ')' }) -join ', ') + ' — rapid rejoins with short stays can indicate an unstable link, a failing content download, or a client crash loop.'+$A+$A)
        }
    } else {
        $null = $sb.Append('_No named player connects were parsed (NPLoader join lines not found in this log)._'+$A+$A)
    }

    # --- Issues by map (Feature 2) ---
    $null = $sb.Append('## Issues by Map'+$A+$A)
    $mi = @($Digest.MapIssues)
    if ($mi.Count -gt 0) {
        $miRows = foreach ($m in $mi) {
            ,@((Format-MdCell $m.Map), [string]$m.Warnings, [string]$m.ScriptWarnings, [string]$m.Errors)
        }
        $null = $sb.Append((Format-MdTable -Headers @('Map','Warnings','Script warnings','Errors') -Aligns @('L','R','R','R') -Rows @($miRows)))
        $null = $sb.Append($A + '_Attribution is by the map active when each line was logged; `(startup)` covers engine/package load before the first map._'+$A+$A)
    } else {
        $null = $sb.Append('_No map-attributable issues._'+$A+$A)
    }

    $null = $sb.Append('## Anti-Cheat / Integrity'+$A+$A)
    $null = $sb.Append('> [!info] ' + (Format-MdCell ([string]$Analysis.anticheat_assessment)) + $A+$A)
    if (@($Digest.AntiCheat).Count -gt 0) {
        $sigRows = foreach ($s in $Digest.AntiCheat) { ,@([string]$s.Count, (Format-MdCell $s.Signature)) }
        $null = $sb.Append((Format-MdTable -Headers @('Count','Signature') -Aligns @('R','L') -Rows @($sigRows)))
        $null = $sb.Append($A)
    } else {
        $null = $sb.Append('_No anti-cheat/integrity anomalies detected in the digest._'+$A+$A)
    }

    # --- IG+ JITTER/DET per-player summary (aggregated; raw lines are never reproduced) ---
    $null = $sb.Append('## IG+ Net & Detection Summary'+$A+$A)
    $ns = @($Digest.NetStats)
    if ($ns.Count -gt 0) {
        $nsRows = foreach ($p in $ns) {
            ,@((Format-MdCell $p.Name), [string]$p.Maps, ('{0:N0}' -f $p.Moves),
               ('{0:0.0} / {1:0}' -f $p.LateAvg, $p.LateMax), ('{0:0.0}%' -f $p.Under2),
               ('{0:0}' -f $p.GapMax), [string]$p.Gaps100, [string]$p.Lost,
               $(if ($null -ne $p.Ping) { '{0:0}' -f $p.Ping } else { '' }),
               $(if ($p.Flags.Count -gt 0) { '⚠ ' + (Format-MdCell ($p.Flags -join '; ')) } else { '' }))
        }
        $null = $sb.Append((Format-MdTable -Headers @('Player','Maps','Moves','Late avg / max ms','≤2 ticks','Max gap ms','Gaps >100ms','Lost','Ping','Flags') -Aligns @('L','R','R','R','R','R','R','R','R','L') -Rows @($nsRows)))
        $null = $sb.Append($A)
        $flaggedN = @($ns | Where-Object { $_.Flags.Count -gt 0 }).Count
        $null = $sb.Append('> [!note] Summed across each player''s maps from IG+ `[JITTER-SUMMARY]`/`[DET-SUMMARY]` lines (' + $flaggedN + ' of ' + $ns.Count + ' flagged). These are IG+ netcode diagnostics, not anti-cheat output, so a flag is a lead, not a verdict. Lateness is measured against the player''s own best arrival of the last few seconds, and high ping, timing spread or an occasional freeze is usually connection quality. Worth a closer look: **gaps>100ms low-loss** (moves arriving late in clumps but not lost, as a lag switch would cause), **eyeRefused** (the client reported an eye height more than 24 units from the server''s, so the server used its own), and other **DET** counters (rare client/server disagreements in translocator, fire or hit prediction). Check those against ACE and a demo. Thresholds: `NetStatFlags` in `config.ps1`.'+$A+$A)
    } else {
        $null = $sb.Append('_No IG+ JITTER/DET summaries in this log._'+$A+$A)
    }

    # No '## Session & Config Overview' section: engine, base directory, mutators and the ~80-entry
    # ServerPackages list are static server config that barely changes between sessions, and the
    # packages line alone ran longer than most of the report. Engine still appears in the
    # frontmatter, map count in the dashboard, and the per-map breakdown in Issues by Map. All of
    # these fields are still collected and still sent to the API (see ConvertTo-DigestText), so the
    # model keeps its config context - only the rendered section is gone.

    # --- Recurring script warnings ---
    $null = $sb.Append('## Recurring Script Warnings'+$A+$A)
    if (@($Digest.ScriptWarnings).Count -gt 0) {
        $sigRows = foreach ($s in $Digest.ScriptWarnings) { ,@([string]$s.Count, (Format-MdCell $s.Signature)) }
        $null = $sb.Append((Format-MdTable -Headers @('Count','Signature') -Aligns @('R','L') -Rows @($sigRows)))
        $null = $sb.Append($A)
    } else { $null = $sb.Append('_None._'+$A+$A) }

    # --- Recurring warnings ---
    $null = $sb.Append('## Recurring Warnings'+$A+$A)
    # 'Failed to load' warnings are rendered ONLY by the Failed-to-Load Offenders section below,
    # which lists the same events with their real package/texture names instead of the digest's
    # <x>/<n> placeholders. Listing both meant counting each of those warnings twice, in a worse
    # form first. This is a render-time filter only: Digest.Warnings still holds them, so the API
    # digest and the trend/NEW-signature diffing are unaffected.
    $warnRows = @(@($Digest.Warnings) | Where-Object { $_.Signature -notmatch '^Failed to load' })
    $warnHidden = @($Digest.Warnings).Count - $warnRows.Count
    if ($warnRows.Count -gt 0) {
        $sigRows = foreach ($s in $warnRows) { ,@([string]$s.Count, (Format-MdCell $s.Signature)) }
        $null = $sb.Append((Format-MdTable -Headers @('Count','Signature') -Aligns @('R','L') -Rows @($sigRows)))
        $null = $sb.Append($A)
        if ($warnHidden -gt 0) {
            $null = $sb.Append('_' + $warnHidden + ' further `Failed to load` signature(s) are listed with their real names in **Failed-to-Load Offenders** below._'+$A+$A)
        }
    } elseif ($warnHidden -gt 0) {
        $null = $sb.Append('_All ' + $warnHidden + ' recurring warning signature(s) this session were `Failed to load` lines - see **Failed-to-Load Offenders** below._'+$A+$A)
    } else { $null = $sb.Append('_None._'+$A+$A) }

    # --- Failed-to-load offenders (verbatim names, all of them) ---
    $null = $sb.Append('## Failed-to-Load Offenders'+$A+$A)
    if (@($Digest.FailedLoads).Count -gt 0) {
        $sigRows = foreach ($s in $Digest.FailedLoads) { ,@([string]$s.Count, (Format-MdCell $s.Signature)) }
        $null = $sb.Append((Format-MdTable -Headers @('Count','Message') -Aligns @('R','L') -Rows @($sigRows)))
        $null = $sb.Append($A)
    } else { $null = $sb.Append('_None._'+$A+$A) }

    # --- Recommendations checklist ---
    $null = $sb.Append('## Recommendations'+$A+$A)
    $recs = @($Analysis.recommendations)
    if ($recs.Count -eq 0) {
        $null = $sb.Append('- [ ] No action required.'+$A+$A)
    } else {
        foreach ($r in $recs) { $null = $sb.Append('- [ ] ' + (Format-MdCell ([string]$r)) + $A) }
        $null = $sb.Append($A)
    }

    # --- Appendix: raw tallies ---
    $null = $sb.Append('> [!note]- Appendix — raw signature tallies & tag histogram'+$A)
    $null = $sb.Append('> **Tag histogram:** ' + (($Digest.TagHistogram.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', ') + $A)
    $appendix = {
        param($title, $list)
        $null = $sb.Append('> '+$A+'> **' + $title + '**'+$A)
        if (@($list).Count -eq 0) { $null = $sb.Append('> - (none)'+$A); return }
        foreach ($s in $list) { $null = $sb.Append('> - `' + $s.Count + 'x` ' + (Format-MdCell $s.Signature) + $A) }
    }
    & $appendix 'Hard errors'      $Digest.Errors
    & $appendix 'Package/version'  $Digest.PackageIssues
    $null = $sb.Append($A)
    $null = $sb.Append('---'+$A)
    $null = $sb.Append('*Generated by UT99 ServerLog Analyzer on ' + (Get-Date).ToString('yyyy-MM-dd HH:mm') + '.*'+$A)

    Set-Content -LiteralPath $OutPath -Value (Protect-MdAngleBrackets $sb.ToString()) -Encoding UTF8
}

# ========================================================================== #
#  Main                                                                       #
# ========================================================================== #

try {
    # 1. Fetch (unless -NoFetch), then decide which local log to analyze.
    if ($ArchiveOnly -and $NoFetch) { throw "-ArchiveOnly cannot be combined with -NoFetch." }
    $fetched = Invoke-ServerFetch

    if ($ArchiveOnly) {
        Write-RunLog INFO ("Archive-only run complete: {0}" -f $fetched)
        exit 0
    }

    if ($LogFile) {
        if (-not (Test-Path $LogFile)) { throw "Specified -LogFile not found: $LogFile" }
        $sourceLogs = @($LogFile)
        Write-RunLog INFO "Analyzing specified log: $LogFile"
    }
    elseif ($Date -or $fetched) {
        # Report one day: -Date, else yesterday (the scheduled run lands just after midnight,
        # while the day's last session is still live and already archived above).
        $day = if ($Date) { $Date.Date } else { (Get-Date).Date.AddDays(-1) }
        $sourceLogs = @(Get-DaySessionLogs -Day $day)
        if (-not $sourceLogs.Count) {
            Write-RunLog WARN ("No archived session opened on {0} - no report written." -f $day.ToString('yyyy-MM-dd'))
            exit 0
        }
        Write-RunLog INFO ("Reporting {0}: {1} session(s): {2}" -f $day.ToString('yyyy-MM-dd'), $sourceLogs.Count, (($sourceLogs | ForEach-Object { Split-Path $_ -Leaf }) -join ', '))
    }
    else {
        throw "Nothing to analyze: -NoFetch was set without -LogFile or -Date."
    }

    # 2. Deterministic digest.
    Write-RunLog INFO "Scanning log into digest..."
    $digest = Get-ServerLogDigest -Path $sourceLogs -TopN ([int]$Config.MaxSignaturesPerBucket)
    Write-RunLog INFO ("Digest: {0} lines, {1} warnings, {2} script warnings, {3} hard errors, {4} unique IPs." -f `
        $digest.LineCount, [int]$digest.WarningTotal, [int]$digest.SWTotal, [int]$digest.ErrorTotal, $digest.Network.UniqueIPs)

    # Report date: -Date > log session date > today.
    $sessionOpen = Get-LogSessionDate -Path $sourceLogs[0]
    $reportDate  = if ($Date) { $Date }
                   elseif ($digest.LogOpen -and $sessionOpen) { $sessionOpen }
                   else { Get-Date }

    # 2b. Duplicate-run guard. Keyed on CONTENT (session open time + line count), not
    # on the filename: the live server.log fetched again while the same session is
    # still running is a legitimate refresh and must pass, while a run that re-digests
    # an unchanged log must not spend an API call. Before this guard the 2026-10-30 and
    # 2026-10-31 runs each rewrote an identical Oct 29 report at full API cost.
    # On a merged day the key is the first session plus the combined line count, so a new
    # session that day also counts as activity.
    # Bypassed for an explicit -LogFile, and overridable with -Force.
    if (-not $Force -and -not $LogFile) {
        $prevStateFile = Join-Path $StateFolder 'last-run.json'
        if (Test-Path $prevStateFile) {
            try { $prev = Get-Content $prevStateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $prev = $null }
            # ConvertFrom-Json turns the stored ISO string back into a [datetime], so both
            # sides are normalized through one zone-insensitive format before comparing -
            # a plain [string] cast yields the culture format and never matches.
            $fmt      = 'yyyy-MM-ddTHH:mm:ss'
            $prevOpen = ''
            if ($prev -and $prev.session_open) {
                try { $prevOpen = ([datetime]$prev.session_open).ToString($fmt) } catch { $prevOpen = '' }
            }
            $curOpen = if ($sessionOpen) { $sessionOpen.ToString($fmt) } else { '' }
            if ($prev -and $prevOpen -and ($prevOpen -eq $curOpen) -and ([int]$prev.line_count -eq [int]$digest.LineCount)) {
                Write-RunLog INFO ("No new log activity since the last run (session {0}, {1:N0} lines unchanged) - skipping analysis and report. Use -Force to override." -f $sessionOpen.ToString('yyyy-MM-dd HH:mm'), $digest.LineCount)
                exit 0
            }
        }
    }

    # 2c. What ended before each server start in this report.
    $digest | Add-Member -NotePropertyName Shutdowns -NotePropertyValue @(Get-ShutdownEvents -Digest $digest -SourceLogs $sourceLogs)

    # 2.5 Trend vs history (Feature 1) - computed before analysis so the model sees it.
    $historyPath = Join-Path $StateFolder 'digest-history.json'
    $trend = Get-Trend -Digest $digest -HistoryPath $historyPath -ReportDate $reportDate
    if ($trend.HasHistory) {
        Write-RunLog INFO ("Trend vs {0}: warnings {1:+#;-#;0}, scriptWarnings {2:+#;-#;0}, hardErrors {3:+#;-#;0}; {4} new signature(s)." -f `
            $trend.PrevDate, $trend.Deltas.Warnings, $trend.Deltas.ScriptWarnings, $trend.Deltas.Errors, @($trend.NewSignatures).Count)
    } else {
        Write-RunLog INFO "No prior history - first analyzed session."
    }

    # 3. Analysis.
    if ($NoAnalysis) {
        Write-RunLog INFO "Skipping Claude analysis (-NoAnalysis)."
        $analysis = [pscustomobject]@{
            summary              = '(Analysis skipped — running in -NoAnalysis mode. Deterministic tallies only.)'
            overall_status       = 'Unknown'
            findings             = @()
            network_assessment   = 'Not analyzed.'
            anticheat_assessment = 'Not analyzed.'
            recommendations      = @()
        }
    } else {
        # Prefer the process env var; fall back to the User-scoped value in case
        # this is running under a scheduled S4U logon that didn't inherit it.
        $apiKey = $env:UT99_ANALYZER_API_KEY
        if (-not $apiKey) { $apiKey = [Environment]::GetEnvironmentVariable('UT99_ANALYZER_API_KEY', 'User') }
        if (-not $apiKey) { throw "UT99_ANALYZER_API_KEY environment variable is not set. Run Setup.ps1 to configure it." }
        $analysis = Invoke-ServerLogAnalysis -Digest $digest -ApiKey $apiKey -Trend $trend -Model $Config.ApiModel -MaxTokens $Config.ApiMaxTokens
    }

    # 4. Report.
    $reportName = $Config.ReportNamePattern -replace '\{date\}', $reportDate.ToString('yyyy-MM-dd')
    $reportPath = Join-Path $LogFolder $reportName
    New-ServerLogReport -Analysis $analysis -Digest $digest -ReportDate $reportDate -OutPath $reportPath -Trend $trend
    Write-RunLog INFO "Report written: $reportPath"

    # 4b. Persist this run into the trend history (after a successful report).
    Save-DigestHistory -Digest $digest -Trend $trend -HistoryPath $historyPath -ReportDate $reportDate
    Write-RunLog INFO "Trend history updated: $historyPath"

    # 5. State.
    $stateFile = Join-Path $StateFolder 'last-run.json'
    @{
        last_run_utc     = (Get-Date).ToUniversalTime().ToString('o')
        source_log       = ($sourceLogs -join '; ')
        # Round-trip format; read back by the duplicate-run guard above.
        session_open     = if ($sessionOpen) { $sessionOpen.ToString('o') } else { '' }
        report_path      = $reportPath
        line_count       = $digest.LineCount
        warnings         = [int]$digest.WarningTotal
        script_warnings  = [int]$digest.SWTotal
        hard_errors      = [int]$digest.ErrorTotal
        unique_ips       = $digest.Network.UniqueIPs
        player_sessions  = [int]$digest.Network.PlayerSessions
        unique_players   = [int]$digest.Network.UniquePlayers
        peak_concurrent  = [int]$digest.Network.PeakConcurrent
        new_signatures   = @($trend.NewSignatures).Count
    } | ConvertTo-Json | Set-Content -Path $stateFile -Encoding UTF8

    # 6. Open if interactive.
    $isInteractive = ([Environment]::UserInteractive) -and ($Host.Name -ne 'ServerRemoteHost')
    if ($isInteractive -and $Config.OpenReportOnInteractiveRun) {
        try { Start-Process $reportPath } catch {}
    }

    Write-RunLog INFO ("Done. Elapsed: {0:N1}s" -f ((Get-Date) - $RunStarted).TotalSeconds)
    Write-RunLog INFO ("Report: $reportPath")

} catch {
    Write-RunLog ERROR ("FATAL: {0}" -f $_.Exception.Message)
    Write-RunLog ERROR ($_.ScriptStackTrace)
    exit 1
}
