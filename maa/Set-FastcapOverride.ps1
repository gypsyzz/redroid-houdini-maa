<#
.SYNOPSIS
    Makes an MAA (MaaAssistantArknights) folder on Windows take its screenshots through fastcap, and keeps
    that setting in step with the folder's own resource\config.json.

.DESCRIPTION
    fastcap is a warm screencap server inside the Redroid container (deployed from the Linux host with
    fastcap/fastcap.sh). MaaCore uses it when resource\config_custom.json, MaaCore's override file, holds
    the General connection preset's screenshot commands changed:
        screencapRawWithGzip: screencap | gzip -1  ->
            /data/local/tmp/fastcap/fastgz 2>/dev/null || (sh /data/local/tmp/fastcap/capture.sh 2>/dev/null || screencap) | gzip -1
        screencapRawByNC:     screencap | nc ...   ->  (sh /data/local/tmp/fastcap/capture.sh 2>/dev/null || screencap) | nc ...
    fastgz takes the frame from the fastcap server and gzips it in parallel. A device without fastgz or
    fastcap falls back step by step to plain screencap. MaaCore reads the file only when MAA starts, and
    only the General preset is changed, so MAA has to be set to that preset (Settings, Connection).

    The override is a full copy of config.json with those two values changed, so it goes stale when an
    update changes config.json and would then silently keep the old settings. This script builds it from
    the folder's current config.json every time. If the two commands cannot be found exactly once in the
    General preset (upstream changed them), no override is built and an existing one is removed, so MAA
    runs on its own config.json.

    -MaaDir          one or more MAA folders, each holding MAA.exe and resource\config.json.
    -Action Status   (default) shows, per folder, whether an override is there, whether it matches what
                     config.json gives now, and whether the running MAA loaded it.
    -Action Apply    writes the override where it is missing or stale.
    -Action Refresh  like Apply, but only for folders that already have an override. Run this after
                     every MAA update, for example from a scheduled task; it never turns fastcap on by
                     itself.
    -Action Remove   deletes the override.
    -OutDir          write to <OutDir>\<folder name>\config_custom.json instead (testing).

    Returns one object per folder: Name, State, Exists (override there afterwards), Changed, Running,
    NeedsRestart (MAA is running and started before the override it should use was written, or before
    it was removed).

.EXAMPLE
    .\Set-FastcapOverride.ps1 -MaaDir 'C:\Tools\MAA' -Action Apply
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'Apply', 'Refresh', 'Remove')][string]$Action = 'Status',
    [Parameter(Mandatory = $true)][string[]]$MaaDir,
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'

$Script:Fast = '(sh /data/local/tmp/fastcap/capture.sh 2>/dev/null || screencap)'
# fastgz reads the frame from the fastcap server and gzips it in parallel; it prints nothing and exits non-zero
# unless the whole frame was done, so "||" falls back to capture.sh | gzip -1, then to plain screencap.
$Script:FastGz = '/data/local/tmp/fastcap/fastgz'
# In the file the quotes inside the command are escaped as \".
$Script:Patches = @(
    @{ Key = 'screencapRawWithGzip'; From = 'exec-out \"screencap | gzip -1\"'; To = ('exec-out \"{0} 2>/dev/null || {1} | gzip -1\"' -f $Script:FastGz, $Script:Fast) },
    @{ Key = 'screencapRawByNC'; From = 'exec-out \"screencap | nc -w 3 [NcAddress] [NcPort]\"'; To = ('exec-out \"{0} | nc -w 3 [NcAddress] [NcPort]\"' -f $Script:Fast) }
)
$Script:Utf8 = New-Object Text.UTF8Encoding($false)

# The override text for one config.json, or $null with the reason in $Why.
function Get-OverrideText {
    param([string]$ConfigPath, [ref]$Why)
    $bytes = [IO.File]::ReadAllBytes($ConfigPath)
    $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $start = 0; if ($bom) { $start = 3 }
    $text = $Script:Utf8.GetString($bytes, $start, $bytes.Length - $start)

    # The General preset: from its configName to the next configName.
    $g = $text.IndexOf('"configName": "General"')
    if ($g -lt 0) { $Why.Value = 'no General preset in config.json'; return $null }
    $next = $text.IndexOf('"configName"', $g + 10)
    if ($next -lt 0) { $next = $text.Length }

    foreach ($p in $Script:Patches) {
        $hits = [regex]::Matches($text, [regex]::Escape($p.From))
        if ($hits.Count -ne 1 -or $hits[0].Index -lt $g -or $hits[0].Index -gt $next) {
            $Why.Value = "the stock $($p.Key) command is not in the General preset exactly once (found $($hits.Count) in the file)"
            return $null
        }
        $text = $text.Remove($hits[0].Index, $p.From.Length).Insert($hits[0].Index, $p.To)
    }

    # Must still be valid JSON with exactly the two values changed in General.
    $j = $text | ConvertFrom-Json
    $gen = @($j.connection | Where-Object { $_.configName -eq 'General' })
    if ($gen.Count -ne 1) { $Why.Value = 'General preset not found after patching'; return $null }
    foreach ($p in $Script:Patches) {
        $want = $p.To.Replace('\"', '"') -replace '^exec-out ', '[Adb] -s [AdbSerial] exec-out '
        if ($gen[0].($p.Key) -ne $want) { $Why.Value = "$($p.Key) is not what was expected after patching"; return $null }
    }
    return $text
}

function Get-Copies {
    foreach ($path in $MaaDir) {
        $dir = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        if (-not $dir -or -not $dir.PSIsContainer) { Write-Warning "Not a folder: $path"; continue }
        $cfg = Join-Path $dir.FullName 'resource\config.json'
        if (-not (Test-Path -LiteralPath $cfg)) { Write-Warning "No resource\config.json in $($dir.FullName); is this an MAA folder?"; continue }
        [pscustomobject]@{ Name = $dir.Name; Dir = $dir.FullName; Config = $cfg }
    }
}

foreach ($c in @(Get-Copies)) {
    $target = Join-Path $c.Dir 'resource\config_custom.json'
    if ($OutDir) { $target = Join-Path (Join-Path $OutDir $c.Name) 'config_custom.json' }
    $exe = Join-Path $c.Dir 'MAA.exe'
    $proc = @(Get-Process -Name MAA -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and ([IO.Path]::GetFullPath($_.Path) -ieq [IO.Path]::GetFullPath($exe)) } catch { $false } })
    $running = $proc.Count -gt 0

    $why = ''
    $expected = Get-OverrideText $c.Config ([ref]$why)
    $exists = Test-Path -LiteralPath $target
    $current = $false
    if ($exists -and $expected) { $current = ([IO.File]::ReadAllText($target, $Script:Utf8) -ceq $expected) }

    $changed = $false
    $state = ''
    switch ($Action) {
        'Status' {
            if (-not $expected) { $state = "cannot build an override: $why" }
            elseif (-not $exists) { $state = 'no override (fastcap off)' }
            elseif ($current) { $state = 'override current' }
            else { $state = 'override STALE (config.json changed since it was written)' }
        }
        'Remove' {
            if ($exists) { Remove-Item -LiteralPath $target -Force; $changed = $true; $state = 'override removed' }
            else { $state = 'no override' }
        }
        default {
            # Apply / Refresh
            if ($Action -eq 'Refresh' -and -not $exists) { $state = 'no override (fastcap off); left as is' }
            elseif (-not $expected) {
                if ($exists) { Remove-Item -LiteralPath $target -Force; $changed = $true; $state = "override REMOVED: $why" }
                else { $state = "no override written: $why" }
            }
            elseif ($current) { $state = 'override current' }
            else {
                $parent = Split-Path -Parent $target
                if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent | Out-Null }
                [IO.File]::WriteAllText($target, $expected, $Script:Utf8)
                $changed = $true
                if ($exists) { $state = 'override rewritten (was stale)' } else { $state = 'override written' }
            }
        }
    }

    # A running MAA uses the file it found when it started.
    $needsRestart = $false
    if ($running -and -not $OutDir) {
        $started = ($proc | Sort-Object StartTime | Select-Object -First 1).StartTime
        $nowExists = Test-Path -LiteralPath $target
        if ($nowExists) { $needsRestart = ((Get-Item -LiteralPath $target).LastWriteTime -gt $started) }
        else { $needsRestart = $changed }
    }
    [pscustomobject]@{ Name = $c.Name; State = $state; Exists = (Test-Path -LiteralPath $target); Changed = $changed; Running = $running; NeedsRestart = $needsRestart }
}

