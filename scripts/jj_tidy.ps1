<#
.SYNOPSIS
Check and compact the jj repository containing the current directory.

.DESCRIPTION
PowerShell port of jj_tidy.sh. Verifies integrity, trims the op log to the last
N days once an operation is older than N + OP_PRUNE_GRACE_DAYS days, and
garbage-collects. The prune rewrites every later operation, so it waits until
the expired operations are at least MIN_PRUNE_PERCENT of the log, or until an
operation is older than N + MAX_PRUNE_DEFER_DAYS days. Changes are confirmed
unless -Yes is supplied. The working copy is snapshotted to report uncommitted
changes in @, including under -DryRun, and again before the first change. Git
progress output is suppressed. -Info reports the op log and object store
without changing anything.

Exit codes: 1 usage, 2 not a jj repo, 3 damaged, 4 busy, 5 maintenance failed.

.PARAMETER Yes
Answer yes to every prompt.

.PARAMETER DryRun
Check and show the proposed work without changing the repo.

.PARAMETER Gc
Offer GC whatever the loose-object count.

.PARAMETER Info
Report operations and objects, then exit without changes.

.PARAMETER KeepDays
Retain at least N days of op log (default 21, minimum 14). Prune only once an
operation is 2 days older than that, and 5% of the log has expired or one is
14 days older.

.PARAMETER Help
Show this help (same as -? or Get-Help).

.EXAMPLE
.\jj_tidy.ps1 -DryRun
.EXAMPLE
.\jj_tidy.ps1 -Yes -KeepDays 30
#>
[CmdletBinding()]
param(
    [Alias('y')][switch]$Yes,
    [switch]$DryRun,
    [switch]$Gc,
    [switch]$Info,
    [int]$KeepDays = 21,
    [Alias('h')][switch]$Help
)

if ($Help) { Get-Help $PSCommandPath -Full; exit 0 }

# Works under Windows PowerShell 5.1 and PowerShell 7.
#
# Quoting: Windows PowerShell 5.1 strips embedded double quotes from arguments to
# native programs, so every jj template/revset here uses jj's single-quoted
# string literals. Those are raw ('\n' is not a newline), so templates emit
# whitespace-separated tokens instead of tab/newline-separated rows, and never
# emit free text (the snapshot description is compared inside the template).

$MIN_LOOSE_COUNT = 50
$MIN_OP_KEEP_DAYS = 14
$OP_PRUNE_GRACE_DAYS = 2
$MIN_PRUNE_PERCENT = 5
$PERCENT_SCALE = 100
$MAX_PRUNE_DEFER_DAYS = 14
$SECONDS_PER_DAY = 86400
$EXIT_USAGE = 1
$EXIT_NOT_JJ = 2
$EXIT_DAMAGED = 3
$EXIT_BUSY = 4
$EXIT_MAINTENANCE = 5
$MULTIPLE_OP_HEADS_ERROR = 'resolved to more than one operation'
$NOT_COLOCATED = 'not counted (not colocated)'
$SNAPSHOT_OP_DESCRIPTION = 'snapshot working copy'

$ErrorActionPreference = 'Continue'

if ($KeepDays -lt $MIN_OP_KEEP_DAYS) {
    $Host.UI.WriteErrorLine("-KeepDays needs a whole number of days, at least $MIN_OP_KEEP_DAYS, got '$KeepDays'")
    exit $EXIT_USAGE
}

function Write-Err([string[]]$Message) {
    foreach ($m in $Message) { $Host.UI.WriteErrorLine($m) }
}

# Yellow on a terminal; plain when redirected, so output stays parseable.
function Write-Warn([string]$Message) {
    if ([Console]::IsOutputRedirected) { Write-Output $Message }
    else { Write-Host $Message -ForegroundColor Yellow }
}

# Print each message as an error line and exit with Code.
function Stop-Script([int]$Code, [string[]]$Message) {
    Write-Err $Message
    exit $Code
}

# ui.color = "always" puts escapes in captured template output, which this
# script parses. Output lines are joined into one string.
function Invoke-Jj {
    $out = & jj.exe --color never @args
    ($out | ForEach-Object { "$_" }) -join "`n"
}

# Split captured output into whitespace-separated tokens.
function Split-Tokens([string]$Text) {
    @($Text -split '\s+' | Where-Object { $_ })
}

# Ask a y/n question; true on yes. -Yes succeeds without prompting. No input is no.
function Confirm-Action([string]$Prompt) {
    if ($Yes) { return $true }
    $answer = Read-Host "$Prompt (y/n)"
    return ($answer -match '^[Yy]')
}

function Get-Now { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

function Format-Ymd([long]$Epoch) {
    [DateTimeOffset]::FromUnixTimeSeconds($Epoch).LocalDateTime.ToString('yyyy-MM-dd')
}

# Returns one object per operation, newest first: Id, Start (epoch seconds) and
# Snapshot (true when the description is the snapshot one). Walks every
# operation, so $null (failure) means the op store is damaged. --at-op @
# refuses to merge multiple operation heads, so the walk is read-only.
function Get-OpRows {
    $tpl = "if(!root, id ++ ' ' ++ time.start().format('%s') ++ ' ' ++ " +
    "if(description.first_line() == '$SNAPSHOT_OP_DESCRIPTION', 's', 'o') ++ ' ')"
    $out = Invoke-Jj --at-op '@' op log --no-graph --ignore-working-copy -T $tpl
    if ($LASTEXITCODE -ne 0) { return $null }
    $tokens = Split-Tokens $out
    if ($tokens.Count % 3 -ne 0) { return $null }
    $rows = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $tokens.Count; $i += 3) {
        $rows.Add([pscustomobject]@{
                Id       = $tokens[$i]
                Start    = [long]$tokens[$i + 1]
                Snapshot = ($tokens[$i + 2] -eq 's')
            })
    }
    # The comma stops PowerShell unrolling an empty or one-element list.
    , $rows.ToArray()
}

# When an operation below the current one (which jj cannot abandon) started
# before Trigger, returns the first operation older than Cutoff. The gap between
# the two stops repeated runs from pruning a few operations at a time. Returns
# Unsafe if a retained timestamp follows an expired one (concurrent histories or
# clock changes): topological order is then not chronological, and the prune is off.
function Find-ExpiredHead($Rows, [long]$Cutoff, [long]$Trigger) {
    $head = $null; $expired = $false; $unsafe = $false; $triggered = $false
    for ($i = 1; $i -lt $Rows.Count; $i++) {
        $r = $Rows[$i]
        if ($r.Start -lt $Trigger) { $triggered = $true }
        if ($r.Start -lt $Cutoff) {
            if (-not $head) { $head = $r.Id }
            $expired = $true
            continue
        }
        if ($expired) { $unsafe = $true }
    }
    if (-not $triggered) { return [pscustomobject]@{ Head = $null; Unsafe = $false } }
    if ($unsafe) { return [pscustomobject]@{ Head = $null; Unsafe = $true } }
    [pscustomobject]@{ Head = $head; Unsafe = $false }
}

# Counts the operations `jj op abandon ..<head>` selects: the ancestors of
# <head>, which need not be every later row of the topological log.
function Measure-OpsThrough([string]$Head) {
    $out = Invoke-Jj --at-op $Head op log --no-graph --ignore-working-copy -T "if(!root, 'x ')"
    if ($LASTEXITCODE -ne 0) { return $null }
    (Split-Tokens $out).Count
}

# jj's short form of an operation id.
function Get-ShortOpId([string]$Id) {
    $out = Invoke-Jj --at-op $Id op log --limit 1 --no-graph --ignore-working-copy -T 'id.short()'
    if ($LASTEXITCODE -ne 0) { return $null }
    $out.Trim()
}

# Parses `git count-objects -v` into a hashtable, or $null on failure.
function Get-GitObjectCounts {
    $out = & git.exe count-objects -v
    if ($LASTEXITCODE -ne 0) { return $null }
    $h = @{}
    foreach ($line in $out) {
        if ("$line" -match '^([\w-]+):\s*(\d+)') { $h[$Matches[1]] = [long]$Matches[2] }
    }
    foreach ($k in 'count', 'size', 'in-pack', 'packs', 'size-pack') {
        if (-not $h.ContainsKey($k)) { return $null }
    }
    $h
}

function Format-Loose($c) { "$($c['count']) ($($c['size']) KiB)" }
function Format-Packed($c) { "$($c['in-pack']) in $($c['packs']) packs ($($c['size-pack']) KiB)" }

# True when a jj process has a working directory or an open file inside the
# repo. jj takes no lock that other jj processes honour, so this is the only way
# to see a command in flight. It cannot see a command that starts later.
# Uses Sysinternals handle.exe when available (no admin needed for your own
# processes); without it, any running jj process counts as busy.
function Test-JjRunningInRepo {
    $procs = @(Get-Process -Name jj -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { return $false }
    if (-not (Get-Command handle.exe -ErrorAction SilentlyContinue)) { return $true }
    $prefix = $script:repoRoot.TrimEnd('\') + '\'
    foreach ($p in $procs) {
        $lines = & handle.exe -accepteula -nobanner -p $p.Id 2>$null
        foreach ($line in $lines) {
            if ("$line" -match '^\s*[0-9A-Fa-f]+:\s+File\s+(?:\([^)]*\)\s+)?(.+?)\s*$') {
                $path = $Matches[1]
                if ($path -eq $script:repoRoot -or $path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                    return $true
                }
            }
        }
    }
    $false
}

# The -Info report. Every read uses --ignore-working-copy, so it takes no
# snapshot and changes nothing.
function Show-Info {
    Write-Output "Repository: $script:repoRoot"
    if ($script:unmergedOps) {
        Write-Output 'Operations: unknown (unmerged concurrent operations)'
    }
    else {
        $rows = Get-OpRows
        if ($null -eq $rows) { Stop-Script $EXIT_DAMAGED "jj operation-log scan failed: $script:repoRoot" }
        $now = Get-Now
        $cutoff = $now - $KeepDays * $SECONDS_PER_DAY
        $total = $rows.Count
        $snapshots = @($rows | Where-Object { $_.Snapshot }).Count
        $expired = @($rows | Where-Object { $_.Start -lt $cutoff }).Count
        $oldest = ($rows | Measure-Object -Property Start -Minimum).Minimum
        Write-Output "Operations: $total"
        Write-Output "Snapshot operations: $snapshots"
        Write-Output "Older than $KeepDays days: $expired"
        Write-Output ("Oldest operation: {0} days ago ({1})" -f [Math]::Floor(($now - $oldest) / $SECONDS_PER_DAY), (Format-Ymd $oldest))
        # jj cannot abandon the current operation, so a lone one has nothing to prune.
        if ($total -gt 1) {
            $threshold = [Math]::Floor(($total * $MIN_PRUNE_PERCENT + $PERCENT_SCALE - 1) / $PERCENT_SCALE)
            $forced = Format-Ymd ($oldest + ($KeepDays + $MAX_PRUNE_DEFER_DAYS) * $SECONDS_PER_DAY)
            Write-Output "Prune threshold: $threshold operations ($MIN_PRUNE_PERCENT% of $total); forced from $forced"
        }
        else {
            Write-Output 'Prune threshold: nothing to prune'
        }
    }
    if ($script:colocated) {
        $c = Get-GitObjectCounts
        if ($null -eq $c) { Stop-Script $EXIT_DAMAGED "git count-objects failed: $script:repoRoot" }
        Write-Output "Loose objects: $(Format-Loose $c)"
        Write-Output "Packed objects: $(Format-Packed $c)"
    }
    else {
        Write-Output "Objects: $NOT_COLOCATED"
    }
}

function Show-Repo {
    Write-Output "Repository: $script:repoRoot"
    if ($script:wcNote) { Write-Warn $script:wcNote }
}

function Show-Summary {
    Show-Repo
    Write-Output "Operations: $script:opCount"
    Write-Output "Loose objects: $script:looseSummary"
    Write-Output "Retention: $KeepDays days"
}

# jj prints UTF-8; make sure captured paths decode correctly under 5.1.
$origEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$origLocation = Get-Location

try {
    $script:repoRoot = (Invoke-Jj root --ignore-working-copy 2>$null).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $script:repoRoot) {
        Stop-Script $EXIT_NOT_JJ "Not in a jj repo: $origLocation"
    }
    Set-Location -LiteralPath $script:repoRoot
    $script:repoRoot = (Get-Item -LiteralPath $script:repoRoot).FullName.TrimEnd('\')

    # This must be the first repository load after `jj root`. jj rejects --at-op @
    # when the repo has several operation heads. Any ordinary jj command would
    # merge them, so the op log stays unread and the prune is skipped. Any other
    # failure means jj cannot load the repository.
    $script:unmergedOps = $false
    $loadError = (& jj.exe --color never --ignore-working-copy --at-op '@' op log --limit 1 --no-graph -T "''" 2>&1 |
        ForEach-Object { "$_" }) -join "`n"
    if ($LASTEXITCODE -ne 0) {
        if ($loadError -notlike "*$MULTIPLE_OP_HEADS_ERROR*") {
            Write-Err $loadError
            Stop-Script $EXIT_DAMAGED "jj could not load the repository: $script:repoRoot"
        }
        $script:unmergedOps = $true
    }

    $script:colocated = Test-Path -LiteralPath (Join-Path $script:repoRoot '.git') -PathType Container

    if ($Info) { Show-Info; exit 0 }

    # jj has no fsck: Get-OpRows walks every operation instead. A damaged repo
    # stops the script before the prune and GC delete objects a repair may need.
    $damaged = $false
    $script:opCount = 'unknown'
    $ageRows = @()
    if (-not $script:unmergedOps) {
        $ageRows = Get-OpRows
        if ($null -eq $ageRows) {
            Write-Err "jj operation-log age scan failed: $script:repoRoot"
            $damaged = $true
            $ageRows = @()
        }
        else {
            $script:opCount = $ageRows.Count
        }
    }

    # A colocated repo shares the git object store, so git fsck covers it and the
    # loose-object count gates the GC prompt. A non-colocated repo has no cheap
    # count, so GC is always offered. --no-dangling hides jj's hidden commits,
    # which only the op log reaches.
    $manyLoose = $true
    $script:looseSummary = $NOT_COLOCATED
    if ($script:colocated) {
        & git.exe fsck --strict --no-dangling --no-progress
        if ($LASTEXITCODE -ne 0) {
            Write-Err "git fsck failed: $script:repoRoot"
            $damaged = $true
        }
        $c = Get-GitObjectCounts
        if ($null -ne $c) {
            $script:looseSummary = Format-Loose $c
            if ($c['count'] -le $MIN_LOOSE_COUNT) { $manyLoose = $false }
        }
        else {
            Write-Err "git count-objects failed: $script:repoRoot"
            $script:looseSummary = 'unknown'
            $damaged = $true
        }
    }

    $script:wcNote = $null

    if ($damaged) {
        Show-Summary
        Stop-Script $EXIT_DAMAGED 'Skipping op-log prune and GC: repair this repository first.'
    }

    # Report uncommitted changes in @. `jj log` snapshots the working copy, which
    # would merge unmerged operation heads or race a running jj command, so those
    # cases skip the check.
    if ($script:unmergedOps) {
        $script:wcNote = '@ not checked: unmerged concurrent operations'
    }
    elseif (Test-JjRunningInRepo) {
        $script:wcNote = '@ not checked: jj is busy in this repository'
    }
    else {
        $wcEmpty = (Invoke-Jj --quiet log -r '@' --no-graph -T empty).Trim()
        if ($LASTEXITCODE -ne 0) { $script:wcNote = '@ check failed (jj log)' }
        elseif ($wcEmpty -eq 'false') { $script:wcNote = '@ is dirty' }
        elseif ($wcEmpty -ne 'true') { $script:wcNote = '@ check failed (jj log)' }
    }

    $expiredHead = $null
    $skipReason = $null
    $cutoff = 0
    if ($script:unmergedOps) {
        $skipReason = 'Skipping op-log prune: unmerged concurrent operations. Any jj command merges them.'
    }
    else {
        $now = Get-Now
        $cutoff = $now - $KeepDays * $SECONDS_PER_DAY
        $trigger = $cutoff - $OP_PRUNE_GRACE_DAYS * $SECONDS_PER_DAY
        $found = Find-ExpiredHead $ageRows $cutoff $trigger
        if ($found.Unsafe) {
            $skipReason = 'Skipping op-log prune: operation timestamps are not monotonic.'
        }
        else {
            $expiredHead = $found.Head
        }
    }

    # Abandoning rewrites every operation after the boundary, so its cost follows
    # the log size. A small share of expired operations waits for more to age out,
    # up to the deferral limit.
    $expiredCount = 0
    $deferNote = $null
    if ($expiredHead) {
        $expiredCount = Measure-OpsThrough $expiredHead
        if ($null -eq $expiredCount) {
            Stop-Script $EXIT_DAMAGED "Could not count operations selected by ..$expiredHead"
        }
        $forceBefore = $cutoff - $MAX_PRUNE_DEFER_DAYS * $SECONDS_PER_DAY
        $oldest = ($ageRows | Select-Object -Skip 1 | Measure-Object -Property Start -Minimum).Minimum
        if (($expiredCount * $PERCENT_SCALE -lt $script:opCount * $MIN_PRUNE_PERCENT) -and ($oldest -ge $forceBefore)) {
            $deferNote = "Op-log prune deferred: $expiredCount of $script:opCount operations expired, under $MIN_PRUNE_PERCENT%"
            $expiredHead = $null
        }
    }

    # A clean repo with no work to offer reports only its path.
    if (-not $expiredHead -and -not $skipReason -and -not $Gc -and -not $manyLoose) {
        Show-Repo
        exit 0
    }

    Show-Summary
    if ($skipReason) { Write-Output $skipReason }
    if ($deferNote) { Write-Output $deferNote }

    if ($expiredHead) {
        Write-Output "Proposed removal: $expiredCount operations"
        $boundary = Get-ShortOpId $expiredHead
        if (-not $boundary) { Stop-Script $EXIT_DAMAGED "Could not read operation $expiredHead" }
        Write-Output "Abandonment boundary: $boundary"
    }

    if ($DryRun) {
        Write-Output 'Dry run: no changes made.'
        exit 0
    }

    # One prompt covers all the work. Only GC reclaims what a prune leaves
    # behind, so a prune always runs with GC.
    $prune = $false
    $doGc = $false
    if ($expiredHead) {
        if (Confirm-Action "Abandon $expiredCount operations older than $KeepDays days and run 'jj util gc'?") {
            $prune = $true
            $doGc = $true
        }
        else {
            Write-Output 'Skipped op-log prune and jj util gc.'
        }
    }
    elseif ($Gc -or $manyLoose) {
        if (Confirm-Action "Run 'jj util gc'?") { $doGc = $true }
        else { Write-Output 'Skipped jj util gc.' }
    }

    if (-not $doGc) { exit 0 }

    if (Test-JjRunningInRepo) {
        Stop-Script $EXIT_BUSY 'Stopping: another jj process appears to be using this repository.'
    }

    & jj.exe --color never --quiet util snapshot
    if ($LASTEXITCODE -ne 0) { Stop-Script $EXIT_MAINTENANCE "jj util snapshot failed: $script:repoRoot" }

    # The snapshot merged any unmerged operation heads, so the integrity walk
    # skipped above runs now, before GC deletes anything.
    if ($script:unmergedOps -and $null -eq (Get-OpRows)) {
        Stop-Script $EXIT_DAMAGED "jj operation-log age scan failed: $script:repoRoot", 'Skipping GC: repair this repository first.'
    }

    # The abandon runs without --ignore-working-copy: the working copy must follow
    # the rewritten current operation, or jj reports it as a sibling of the op log.
    if ($prune) {
        & jj.exe --color never op abandon "..$expiredHead"
        if ($LASTEXITCODE -ne 0) { Stop-Script $EXIT_MAINTENANCE "jj op abandon failed: $script:repoRoot" }
    }

    # `jj util gc` respects jj's op log and keep-refs, which raw git gc does not.
    # Its default two-week grace period protects files a concurrent command has
    # just written. The snapshot above lets GC skip the working copy. Git's
    # progress output is captured and shown only on failure.
    Write-Output 'Running jj util gc...'
    $gcLog = (& jj.exe --color never util gc --ignore-working-copy 2>&1 | ForEach-Object { "$_" }) -join "`n"
    if ($LASTEXITCODE -ne 0) {
        Write-Err $gcLog
        Stop-Script $EXIT_MAINTENANCE "jj util gc failed: $script:repoRoot"
    }

    $postRows = Get-OpRows
    if ($null -eq $postRows) {
        Stop-Script $EXIT_MAINTENANCE "Could not read post-maintenance operation count: $script:repoRoot"
    }
    Write-Output "Post-maintenance operations: $($postRows.Count)"

    $postLoose = $NOT_COLOCATED
    if ($script:colocated) {
        $c = Get-GitObjectCounts
        if ($null -eq $c) {
            Stop-Script $EXIT_MAINTENANCE "Could not read post-maintenance loose-object count: $script:repoRoot"
        }
        $postLoose = Format-Loose $c
    }
    Write-Output "Post-maintenance loose objects: $postLoose"
}
finally {
    [Console]::OutputEncoding = $origEncoding
    Set-Location $origLocation
}

# Explicit, so callers (gc_repos.ps1) see 0 rather than a stale $LASTEXITCODE.
exit 0
