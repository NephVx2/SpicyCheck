<#
.SYNOPSIS
    Windows 11 Maintenance - V7.3.5
    fastfetch-style system display + health diagnostics + full maintenance.
.DESCRIPTION
    Phases: system information, health diagnostics, cleanup, repair (DISM / SFC / BCD),
    disk optimization, HTML report and JSON report.
    The JSON report is ALWAYS written (also on -Skip*, -Silent, HTML failure or fatal error;
    a fatal error produces a partial JSON with Status = 'Aborted').
.PARAMETER SkipCleanup
    Skips the cleanup phase.
.PARAMETER SkipRepair
    Skips the repair phase (DISM / SFC / BCD).
.PARAMETER SkipOptimization
    Skips the disk optimization phase (TRIM / defrag / component store cleanup).
.PARAMETER Silent
    Disables all console output and every interactive prompt.
.PARAMETER ExportJSON
    DEPRECATED - accepted for compatibility (launchers, scheduled tasks, auto-elevation)
    but has no effect: the JSON report is now always produced.
.PARAMETER AllowExternalDefrag
    NEW. Allows defragmentation of an external USB hard disk, only when it is positively
    identified as rotational with High confidence (NTFS, fixed volume). Without this switch
    external disks are never defragmented.
.PARAMETER SelfTest
    Runs a battery of non-destructive internal tests, writes selftest_<stamp>.json
    and exits. No system changes are made.
.NOTES
    Exit codes: 0 = completed, 1 = completed with at least one ERROR, 2 = aborted (fatal error).
#>
[CmdletBinding()]
param(
    [switch]$SkipCleanup,
    [switch]$SkipRepair,
    [switch]$SkipOptimization,
    [switch]$Silent,
    [switch]$ExportJSON,
    [switch]$SelfTest,
    [switch]$AllowExternalDefrag
)

# ════════════════════════════════════════════════════════════════
#  AUTO-ELEVATION
# ════════════════════════════════════════════════════════════════
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent()
)

if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {

    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        Write-Host '  This script must be run from a saved .ps1 file to be able to self-elevate.' -ForegroundColor Red
        exit 1
    }

    # Relaunch with the SAME host (powershell.exe or pwsh.exe) that started the script.
    $hostExe = $null
    try { $hostExe = (Get-Process -Id $PID -ErrorAction Stop).Path } catch { $hostExe = $null }
    if ([string]::IsNullOrWhiteSpace($hostExe)) { $hostExe = 'powershell.exe' }

    $ArgList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    foreach ($sw in 'SkipCleanup', 'SkipRepair', 'SkipOptimization', 'Silent', 'ExportJSON', 'SelfTest', 'AllowExternalDefrag') {
        if (Get-Variable -Name $sw -ValueOnly) { $ArgList += " -$sw" }
    }

    try {
        Start-Process -FilePath $hostExe -Verb RunAs -ArgumentList $ArgList -ErrorAction Stop
    } catch {
        Write-Host "  Elevation was cancelled or failed: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    exit 0
}

# ════════════════════════════════════════════════════════════════
#  INITIALIZATION
# ════════════════════════════════════════════════════════════════
# NOTE: no global 'SilentlyContinue' any more. Invoke-Step switches to 'Stop' inside each
# step so that failures are reported as ERROR instead of being swallowed.
$ErrorActionPreference  = 'Continue'
# Windows PowerShell 5.1 draws cmdlet progress bars over the console buffer (observed: lines glued together in the console).
# Module cmdlets (Storage, NetAdapter, CIM) only see the GLOBAL preference, so it is set globally and restored in 'finally'.
$Script:SavedProgressPreference = $global:ProgressPreference
$global:ProgressPreference      = 'SilentlyContinue'
$Script:Version         = '7.3.5'
$Script:SchemaVersion   = '1.0'
$Script:StartTime       = Get-Date
$Script:Stamp           = $Script:StartTime.ToString('yyyyMMdd_HHmmss')
$Script:Results         = [System.Collections.Generic.List[object]]::new()
$Script:Health          = [System.Collections.Generic.List[object]]::new()
$Script:SysInfo         = [ordered]@{}
$Script:Sante           = $null
$Script:ReportPath      = ''
$Script:JsonPath        = ''
$Script:JsonWritten     = $false
$Script:Fatal           = $null
$Script:TotalSteps      = 0
$Script:CurrentStep     = 0
$Script:TestResults     = [System.Collections.Generic.List[object]]::new()
$Script:TestPass        = 0
$Script:TestFail        = 0
$Script:TestTotal       = 0
$Script:CimCache        = @{}
$Script:DiskClassCache  = @{}
$Script:Inventory       = $null
$Script:GlobalTrim      = $null
$Script:GpuCache        = $null
$Script:DismCorrupted   = $false
$Script:DismInfo        = [ordered]@{}
$Script:SfcInfo         = $null
$Script:LogFailures     = 0
$Script:Notes           = [System.Collections.Generic.List[string]]::new()
$Script:Utf8NoBom       = New-Object System.Text.UTF8Encoding($false)

$Script:RootWanted = Join-Path $env:USERPROFILE 'Desktop\Maintenance_Reports\SpicyCheck'
$Script:Root       = $Script:RootWanted
$Script:ErrFile    = Join-Path $env:USERPROFILE 'Desktop\MAINTENANCE_ERROR.txt'

# Console width (frames): 94 when the window allows it, shrinks to fit otherwise.
$Script:W = 94


# ════════════════════════════════════════════════════════════════
#  BASE UTILITIES
# ════════════════════════════════════════════════════════════════

function Resolve-ReportFolder {
    # Returns a writable report folder. Falls back to %TEMP% (and records it) if the Desktop folder is not writable.
    $cand = @($Script:RootWanted, (Join-Path $env:TEMP 'SpicyCheck_Reports'))
    foreach ($c in $cand) {
        try {
            if (-not (Test-Path -LiteralPath $c)) { New-Item -ItemType Directory -Path $c -Force -ErrorAction Stop | Out-Null }
            $probe = Join-Path $c ('.write_probe_' + [guid]::NewGuid().ToString('N') + '.tmp')
            [System.IO.File]::WriteAllText($probe, 'x')
            Remove-Item -LiteralPath $probe -Force -ErrorAction Stop
            if ($c -ne $Script:RootWanted) { $Script:Notes.Add("Report folder '$($Script:RootWanted)' is not writable - fallback to '$c'") }
            return $c
        } catch {
            $Script:Notes.Add("Report folder '$c' unusable: $($_.Exception.Message)")
        }
    }
    return $env:TEMP
}

function Write-Log {
    param([string]$Msg, [string]$Lvl = 'INFO')
    try {
        $line = "[$(Get-Date -Format 'HH:mm:ss')][$Lvl] $Msg`r`n"
        [System.IO.File]::AppendAllText($Script:LogFile, $line, $Script:Utf8NoBom)
    } catch { $Script:LogFailures++ }
}

function Add-Result {
    param(
        [string]$Op,
        [ValidateSet('OK', 'WARN', 'ERROR', 'SKIP', 'UNKNOWN')][string]$St,
        $Data = '',
        [string]$Sec = '',
        [hashtable]$Extra = $null
    )
    $Script:Results.Add([PSCustomObject]@{ Op = $Op; St = $St; Data = "$Data"; Time = Get-Date; Sec = $Sec; Extra = $Extra })
}

function Add-Health {
    param([string]$Comp, [string]$Val, [string]$St, [string]$Det = '')
    $Script:Health.Add([PSCustomObject]@{ Comp = $Comp; Val = $Val; St = $St; Det = $Det })
}

function ConvertTo-ResultStatus {
    param([string]$HealthSt)
    switch ($HealthSt) { 'GOOD' { 'OK' } 'MEDIUM' { 'WARN' } 'CRITICAL' { 'ERROR' } default { 'UNKNOWN' } }
}

function wc {
    param([string]$t, [string]$c = 'White', [switch]$n)
    if ($Silent) { return }
    if ($n) { Write-Host $t -ForegroundColor $c -NoNewline } else { Write-Host $t -ForegroundColor $c }
}

# Silent-aware replacement for Write-Host (keeps the same parameter names)
function wh {
    param(
        [Parameter(Position = 0)][AllowEmptyString()][string]$Object = '',
        [string]$ForegroundColor,
        [string]$BackgroundColor,
        [switch]$NoNewline
    )
    if ($Silent) { return }
    $p = @{ Object = $Object; NoNewline = [bool]$NoNewline }
    if ($ForegroundColor) { $p['ForegroundColor'] = $ForegroundColor }
    if ($BackgroundColor) { $p['BackgroundColor'] = $BackgroundColor }
    Write-Host @p
}

function New-Bar {
    param([int]$Pct, [int]$Len = 22)
    $Pct = [math]::Max(0, [math]::Min(100, $Pct))
    $f = [math]::Min([math]::Round($Pct * $Len / 100), $Len)
    return ('█' * $f) + ('░' * ($Len - $f))
}

function Format-Duration {
    param([timespan]$Span)
    if ($Span.TotalHours -ge 1) { return '{0}h {1:00}m {2:00}s' -f [int][math]::Floor($Span.TotalHours), $Span.Minutes, $Span.Seconds }
    return '{0}m {1:00}s' -f [int][math]::Floor($Span.TotalMinutes), $Span.Seconds
}

function Remove-ControlChars {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return ($Text -replace '[\x00-\x1F\x7F]', ' ')
}

function Write-TextFileAtomic {
    # UTF-8 WITHOUT BOM on both PS 5.1 and 7; temp file + move so a truncated file is never left behind.
    param([string]$Path, [string]$Content)
    $tmp = "$Path.tmp"
    try {
        [System.IO.File]::WriteAllText($tmp, $Content, $Script:Utf8NoBom)
        if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
        [System.IO.File]::Move($tmp, $Path)
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        throw
    }
}

function ConvertTo-HresultText {
    param([long]$Code)
    return ('0x{0:X8}' -f ($Code -band 0xFFFFFFFFL))
}

# ── Step runner (single implementation; replaces Invoke-Step + Invoke-DiagStep) ──
function New-StepResult {
    param([ValidateSet('OK', 'WARN', 'ERROR', 'SKIP', 'UNKNOWN')][string]$St, [string]$Msg, [hashtable]$Extra = $null)
    return @{ __step = $true; St = $St; Msg = $Msg; Extra = $Extra }
}

function Invoke-Step {
    <#
      Runs a block with $ErrorActionPreference = 'Stop' so that failures are really reported.
      The block returns either a string (-> OK) or New-StepResult (explicit status).
    #>
    param([string]$Name, [string]$Label, [string]$Sec = '', [scriptblock]$Block)
    try {
        $out = @(& {
                $ErrorActionPreference = 'Stop'
                & $Block
            })
        $r = $null
        foreach ($o in $out) { if ($o -is [hashtable] -and $o.ContainsKey('__step')) { $r = $o } }
        if ($null -eq $r) {
            $txt = ''
            foreach ($o in $out) { if ($o -is [string] -and $o) { $txt = $o } }
            if (-not $txt) { $txt = 'Operation completed' }
            $r = New-StepResult 'OK' $txt
        }
        Write-Log "$Name : $($r.St) - $($r.Msg)" $r.St
        Add-Result $Name $r.St $r.Msg $Sec $r.Extra
        Write-StepLine $Label "$($r.Msg)" $r.St
    } catch {
        $e = $_.Exception.Message
        Write-Log "$Name ERROR: $e" 'ERROR'
        Add-Result $Name 'ERROR' $e $Sec
        Write-StepLine $Label "ERROR: $e" 'ERROR'
    }
}

# ── Native command capture ───────────────────────────────────────
function Get-SystemExe {
    param([string]$Name)
    $dir = Join-Path $env:SystemRoot 'System32'
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { $dir = Join-Path $env:SystemRoot 'Sysnative' }
    return (Join-Path $dir $Name)
}

function ConvertFrom-NativeBytes {
    <#
      Decodes the raw bytes written by dism.exe / sfc.exe / bcdedit.exe:
      UTF-16LE (sfc.exe: NUL bytes interleaved) -> strict UTF-8 -> OEM code page.
      Root cause of the garbled "DÚbut" seen in the v7.3.2 log: UTF-16LE decoded as CP850.
    #>
    param([byte[]]$Bytes, [int]$OemCodePage = 0)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        return [System.Text.Encoding]::Unicode.GetString($Bytes, 2, $Bytes.Length - 2)
    }
    $nul = 0
    foreach ($b in $Bytes) { if ($b -eq 0) { $nul++ } }
    if ($nul -gt ($Bytes.Length / 4)) { return [System.Text.Encoding]::Unicode.GetString($Bytes) }
    try {
        $strict = New-Object System.Text.UTF8Encoding($false, $true)
        return $strict.GetString($Bytes)
    } catch { $utf8Failed = $true }
    if ($OemCodePage -le 0) { $OemCodePage = [System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage }
    try { $enc = [System.Text.Encoding]::GetEncoding($OemCodePage) } catch { $enc = [System.Text.Encoding]::Default }
    return $enc.GetString($Bytes)
}

function ConvertTo-CleanOutput {
    # Removes NUL / control characters left by dism.exe / sfc.exe output (kept from v7.3.2).
    param([string]$Raw)
    if ($null -eq $Raw) { return '' }
    $c = $Raw -replace "`0", ''
    return ($c -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ' ')
}

function Compress-NativeOutput {
    # Collapses progress-bar lines (CR-separated) and blank lines so logs stay readable.
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $keep = New-Object System.Collections.Generic.List[string]
    $pendingProgress = $null
    foreach ($line in ($Text -split "`r`n|`r|`n")) {
        $l = $line.TrimEnd()
        if ($l.Trim() -eq '') { continue }
        $isBar = ($l -match '^\s*\[[=\s\-]*\d{1,3}([.,]\d)?%[=\s\-]*\]\s*$')
        $isSfc = ($l -match '(?i)^\s*(verification|v.rification|la v.rification est).{0,30}\d{1,3}\s*%.{0,30}(complete|termin.e)\.?\s*$')
        if ($isBar -or $isSfc) { $pendingProgress = $l; continue }
        if ($null -ne $pendingProgress) { $keep.Add($pendingProgress); $pendingProgress = $null }
        $keep.Add($l)
    }
    if ($null -ne $pendingProgress) { $keep.Add($pendingProgress) }
    return ($keep -join "`r`n")
}

function Read-AllBytesShared {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [byte[]]@() }
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $ms = New-Object System.IO.MemoryStream
        $fs.CopyTo($ms)
        return $ms.ToArray()
    } finally { $fs.Dispose() }
}

function Invoke-NativeCapture {
    <#
      Runs an executable with stdout/stderr redirected to temp files (reliable exit code, no
      pipeline/encoding surprises, optional timeout WITHOUT killing the process).
    #>
    param([string]$FilePath, [string]$Arguments = '', [int]$TimeoutSec = 600)
    $res = [ordered]@{ Started = $false; ExitCode = -1; TimedOut = $false; Text = ''; Seconds = 0.0; Error = '' }
    $tmpOut = Join-Path $Script:Root ('native_' + [guid]::NewGuid().ToString('N') + '.out')
    $tmpErr = "$tmpOut.err"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $sp = @{ FilePath = $FilePath; NoNewWindow = $true; PassThru = $true; RedirectStandardOutput = $tmpOut; RedirectStandardError = $tmpErr; ErrorAction = 'Stop' }
        if ($Arguments) { $sp['ArgumentList'] = $Arguments }
        $p = Start-Process @sp
        $res.Started = $true
        $null = $p.Handle   # PS 5.1: keeps ExitCode readable
        if ($p.WaitForExit($TimeoutSec * 1000)) {
            $p.WaitForExit()
            $res.ExitCode = [int]$p.ExitCode
        } else {
            $res.TimedOut = $true
        }
    } catch {
        $res.Error = $_.Exception.Message
    }
    $sw.Stop()
    $res.Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    try {
        $txt = ConvertFrom-NativeBytes (Read-AllBytesShared $tmpOut)
        $etxt = ConvertFrom-NativeBytes (Read-AllBytesShared $tmpErr)
        $all = ConvertTo-CleanOutput ($txt + "`r`n" + $etxt)
        $res.Text = Compress-NativeOutput $all
    } catch { $res.Error = ($res.Error + ' | read output: ' + $_.Exception.Message).Trim(' |') }
    foreach ($f in $tmpOut, $tmpErr) {
        if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    }
    return [PSCustomObject]$res
}


# ════════════════════════════════════════════════════════════════
#  PURE DECISION FUNCTIONS (no system access - unit-tested by -SelfTest)
# ════════════════════════════════════════════════════════════════

# ── DISM ─────────────────────────────────────────────────────────
function Get-DismCodeInfo {
    # Indicative mapping (exit code or HRESULT). Entries marked (indicative) must be confirmed on a real failure.
    param([long]$Code)
    $hex = (ConvertTo-HresultText $Code).ToLower()
    switch ($Code) {
        0    { return @{ Kind = 'Success'; Msg = 'Success'; Next = '' } }
        3010 { return @{ Kind = 'SuccessReboot'; Msg = 'Success, restart required'; Next = 'Restart Windows.' } }
        87   { return @{ Kind = 'Error'; Msg = 'Invalid parameter (87)'; Next = 'Check the DISM command line.' } }
        740  { return @{ Kind = 'Error'; Msg = 'Elevation required (740)'; Next = 'Run from an elevated session.' } }
        1722 { return @{ Kind = 'Error'; Msg = 'RPC server unavailable (1722)'; Next = 'Check the RPC / Windows Modules Installer services.' } }
        1726 { return @{ Kind = 'Error'; Msg = 'Remote procedure call failed (1726)'; Next = 'Check the RPC / Windows Modules Installer services.' } }
    }
    switch ($hex) {
        '0x800f081f' { return @{ Kind = 'Error'; Msg = 'Source files not found (0x800f081f)'; Next = 'Re-run with /Source:<install.wim or ESD> /LimitAccess, or run Windows Update first.' } }
        '0x800f0906' { return @{ Kind = 'Error'; Msg = 'Could not download source files (0x800f0906)'; Next = 'Check Internet access / Windows Update, or provide /Source.' } }
        '0x800f0954' { return @{ Kind = 'Error'; Msg = 'Windows Update / WSUS unreachable (0x800f0954)'; Next = 'Check WSUS policy (UseWUServer) or provide /Source.' } }
        '0x800f0950' { return @{ Kind = 'Error'; Msg = 'Servicing source problem (0x800f0950, indicative)'; Next = 'See the DISM log (dism_*.log).' } }
        '0x800f0902' { return @{ Kind = 'Error'; Msg = 'Servicing operation failed to start (0x800f0902, indicative: another operation may be running)'; Next = 'Wait for running servicing operations, restart, retry.' } }
        '0x800f0922' { return @{ Kind = 'Error'; Msg = 'CBS transaction failed (0x800f0922, indicative: low space or pending restart)'; Next = 'Free disk space, restart, retry.' } }
        '0x80070005' { return @{ Kind = 'Error'; Msg = 'Access denied (0x80070005)'; Next = 'Run elevated; check security software.' } }
        '0x80070070' { return @{ Kind = 'Error'; Msg = 'Not enough disk space (0x80070070)'; Next = 'Free disk space on the system volume.' } }
    }
    return @{ Kind = 'Error'; Msg = "DISM failed (exit code $Code / $hex)"; Next = 'See the DISM log (dism_*.log).' }
}

function Get-HresultFromText {
    param([string]$Text)
    $m = [regex]::Match($Text, '(?i)(?:error|erreur)\s*:?\s*(0x[0-9a-f]{8})')
    if ($m.Success) { return $m.Groups[1].Value.ToLower() }
    return ''
}

function Get-DismHealthVerdict {
    <#
      CheckHealth / ScanHealth verdict.
      State: Healthy | Repairable | NonRepairable | Failed | Unknown   (Unknown and Failed are NEVER OK)
      Positive-pattern detection; "not repairable" is tested BEFORE "repairable".
      Healthy FR text confirmed on a real run; the other FR/EN strings are patterns to verify on real output.
    #>
    param([int]$ExitCode, [string]$Text, [bool]$Started = $true, [bool]$TimedOut = $false)
    $t = (($Text) -replace '\s+', ' ')
    $v = [ordered]@{ State = 'Unknown'; Reason = ''; ExitCode = $ExitCode; Hresult = (Get-HresultFromText $t); RebootRequired = ($ExitCode -eq 3010); Next = '' }
    $rxHealthy = '(?i)no component store corruption detected|aucun endommagement du magasin de composants'
    $rxNonRep = "(?i)(is|est) (not|pas) repairable|cannot be repaired|can.?t be repaired|non[\s-]?r.parable|irr.parable|n.est pas r.parable|ne peut pas .tre r.par"
    $rxRep = '(?i)component store is repairable|r.parable|peut .tre r.par'
    if (-not $Started) { $v.State = 'Failed'; $v.Reason = 'Command could not be started'; return [PSCustomObject]$v }
    if ($TimedOut) { $v.State = 'Failed'; $v.Reason = 'Timeout: DISM is still running (not killed)'; return [PSCustomObject]$v }
    if ($t -match $rxNonRep) { $v.State = 'NonRepairable'; $v.Reason = 'Component store is NOT repairable'; return [PSCustomObject]$v }
    if ($t -match $rxRep) { $v.State = 'Repairable'; $v.Reason = 'Component store corruption detected (repairable)'; return [PSCustomObject]$v }
    if ($ExitCode -ne 0 -and $ExitCode -ne 3010) {
        $ci = if ($v.Hresult) { Get-DismCodeInfo ([Convert]::ToInt64($v.Hresult.Substring(2), 16)) } else { Get-DismCodeInfo $ExitCode }
        $v.State = 'Failed'; $v.Reason = $ci.Msg; $v.Next = $ci.Next; return [PSCustomObject]$v
    }
    if ($t -match $rxHealthy) { $v.State = 'Healthy'; $v.Reason = 'No component store corruption detected'; return [PSCustomObject]$v }
    $v.State = 'Unknown'; $v.Reason = "Exit code $ExitCode but no recognizable health message (truncated output or unsupported language)"
    return [PSCustomObject]$v
}

function Get-DismOperationVerdict {
    # RestoreHealth / StartComponentCleanup / AnalyzeComponentStore: State = Succeeded | Failed | Unknown
    param([int]$ExitCode, [string]$Text, [bool]$Started = $true, [bool]$TimedOut = $false)
    $t = (($Text) -replace '\s+', ' ')
    $v = [ordered]@{ State = 'Unknown'; Reason = ''; ExitCode = $ExitCode; Hresult = (Get-HresultFromText $t); RebootRequired = ($ExitCode -eq 3010); Next = '' }
    if (-not $Started) { $v.State = 'Failed'; $v.Reason = 'Command could not be started'; return [PSCustomObject]$v }
    if ($TimedOut) { $v.State = 'Failed'; $v.Reason = 'Timeout: DISM is still running (not killed)'; return [PSCustomObject]$v }
    $failed = ($ExitCode -ne 0 -and $ExitCode -ne 3010)
    if ($v.Hresult -or $failed) {
        $code = if ($v.Hresult) { [Convert]::ToInt64($v.Hresult.Substring(2), 16) } else { $ExitCode }
        if ($t -match '(?i)source files? could not be found|fichiers? sources? .{0,20}introuvables?') { $code = [Convert]::ToInt64('800f081f', 16) }
        $ci = Get-DismCodeInfo $code
        if ($failed -or $ci.Kind -eq 'Error') { $v.State = 'Failed'; $v.Reason = $ci.Msg; $v.Next = $ci.Next; return [PSCustomObject]$v }
    }
    if ($t -match '(?i)operation completed successfully|restore operation completed|l.op.ration a r.ussi|restauration .{0,30}(r.ussi|correctement|termin)') {
        $v.State = 'Succeeded'; $v.Reason = 'Operation completed successfully'; return [PSCustomObject]$v
    }
    $v.State = 'Unknown'; $v.Reason = "Exit code $ExitCode but no success message found"
    return [PSCustomObject]$v
}

function Get-DismCleanupRecommendation {
    # AnalyzeComponentStore: 'Yes' | 'No' | 'Unknown'  (patterns to verify on real FR output)
    param([string]$Text)
    $t = (($Text) -replace '\s+', ' ')
    $m = [regex]::Match($t, '(?i)(?:cleanup|clean-up) recommended\s*:\s*(yes|no)|nettoyage[^:]{0,60}recommand[^:]{0,20}:\s*(oui|non)')
    if (-not $m.Success) { return 'Unknown' }
    $x = ($m.Groups[1].Value + $m.Groups[2].Value).ToLower()
    if ($x -eq 'yes' -or $x -eq 'oui') { return 'Yes' }
    return 'No'
}

function ConvertTo-ImageHealthState {
    # Repair-WindowsImage .ImageHealthState (string or numeric after PS 7 deserialization) - to confirm on machine
    param($Value)
    switch ("$Value") {
        'Healthy' { 'Healthy' } '0' { 'Healthy' }
        'Repairable' { 'Repairable' } '1' { 'Repairable' }
        'NonRepairable' { 'NonRepairable' } '2' { 'NonRepairable' }
        default { 'Unknown' }
    }
}

# ── SFC ──────────────────────────────────────────────────────────
function Get-SfcVerdict {
    <#
      State: Healthy | Repaired | NotRepairable | CouldNotRun | PendingReboot | Failed | Unknown
      The default case is now UNKNOWN (v7.3.2 returned OK = false negative).
      Healthy FR text confirmed on a real run (UTF-16LE decoded correctly); other strings: verify on real output.
    #>
    param([int]$ExitCode, [string]$Text, [bool]$Started = $true, [bool]$TimedOut = $false)
    $t = (($Text) -replace '\s+', ' ')
    $v = [ordered]@{ State = 'Unknown'; Reason = ''; ExitCode = $ExitCode }
    if (-not $Started) { $v.State = 'Failed'; $v.Reason = 'Command could not be started'; return [PSCustomObject]$v }
    if ($TimedOut) { $v.State = 'Failed'; $v.Reason = 'Timeout: sfc is still running (not killed)'; return [PSCustomObject]$v }
    if ($t -match '(?i)found corrupt files but was unable to (fix|repair)|trouv. des fichiers .{0,25}(endommag|corrompu).{0,60}mais n.a pas pu|unable to fix some of them|pas pu .{0,20}r.parer') {
        $v.State = 'NotRepairable'; $v.Reason = 'Corrupt files found but NOT all repaired (run DISM RestoreHealth, check CBS.log)'; return [PSCustomObject]$v
    }
    if ($t -match '(?i)system repair pending|r.paration .{0,40}en attente') {
        $v.State = 'PendingReboot'; $v.Reason = 'A system repair is pending: restart Windows, then re-run SFC'; return [PSCustomObject]$v
    }
    if ($t -match '(?i)could not start the repair service|n.a pas pu d.marrer le service de r.paration') {
        $v.State = 'CouldNotRun'; $v.Reason = 'SFC could not start the repair service'; return [PSCustomObject]$v
    }
    if ($t -match '(?i)(could not|did not|n.a pas pu).{0,20}(perform|complete|effectuer).{0,25}(requested|demand)') {
        $v.State = 'CouldNotRun'; $v.Reason = 'SFC could not perform the requested operation (try Safe Mode)'; return [PSCustomObject]$v
    }
    if ($t -match '(?i)found corrupt files and successfully repaired|trouv. des fichiers .{0,25}(endommag|corrompu).{0,60}(et les a r.par|avec succ)') {
        $v.State = 'Repaired'; $v.Reason = 'Corrupt files found and repaired (re-run SFC to confirm)'; return [PSCustomObject]$v
    }
    if ($t -match '(?i)did not find any integrity violations|aucune violation d.int.grit.|aucune violation') {
        if ($ExitCode -eq 0 -or $ExitCode -eq 3010) { $v.State = 'Healthy'; $v.Reason = 'No integrity violations'; return [PSCustomObject]$v }
    }
    if ($ExitCode -ne 0 -and $ExitCode -ne 3010) { $v.State = 'Failed'; $v.Reason = "sfc exit code $ExitCode"; return [PSCustomObject]$v }
    $v.State = 'Unknown'; $v.Reason = 'No recognizable SFC result message (truncated output or unsupported language)'
    return [PSCustomObject]$v
}

# ── TRIM global state ────────────────────────────────────────────
function Get-TrimGlobalState {
    # Parses NUMERIC values only (fsutil text is localized). Handles 1-line (old) and 2-line (NTFS/ReFS) output.
    param([string]$Text)
    $s = [ordered]@{ Ntfs = $null; ReFS = $null; Parsed = $false }
    foreach ($m in [regex]::Matches($Text, '(?im)^\s*(?:(NTFS|ReFS)\s+)?DisableDeleteNotify\s*=\s*(\d+)')) {
        $val = [int]$m.Groups[2].Value
        $fs = $m.Groups[1].Value
        if ($fs -eq 'ReFS') { $s.ReFS = $val } else { $s.Ntfs = $val }
        $s.Parsed = $true
    }
    return [PSCustomObject]$s
}

# ── Disk classification ──────────────────────────────────────────
function ConvertTo-BusTypeName {
    param($Bus)
    $map = @{ '0' = 'Unknown'; '1' = 'SCSI'; '2' = 'ATAPI'; '3' = 'ATA'; '4' = '1394'; '5' = 'SSA'; '6' = 'Fibre Channel'; '7' = 'USB'; '8' = 'RAID'; '9' = 'iSCSI'; '10' = 'SAS'; '11' = 'SATA'; '12' = 'SD'; '13' = 'MMC'; '14' = 'Virtual'; '15' = 'File Backed Virtual'; '16' = 'Storage Spaces'; '17' = 'NVMe'; '18' = 'SCM'; '19' = 'UFS' }
    $s = "$Bus".Trim()
    if ($s -match '^\d+$' -and $map.ContainsKey($s)) { return $map[$s] }
    if ($s -match '^(Spaces|StorageSpaces)$') { return 'Storage Spaces' }
    if ($s -match '^FileBackedVirtual$') { return 'File Backed Virtual' }
    if ($s -eq '') { return 'Unknown' }
    return $s
}

function ConvertTo-MediaTypeName {
    param($Media)
    $s = "$Media".Trim()
    switch ($s) { '3' { 'HDD' } '4' { 'SSD' } '5' { 'SCM' } '0' { 'Unspecified' } '' { 'Unspecified' } default { $s } }
}

function Get-SpindleState {
    # 0 = non rotational; > 0 and <> 0xFFFFFFFF = rotational; 0xFFFFFFFF / null / negative = NO information
    param($Speed)
    if ($null -eq $Speed -or "$Speed" -eq '') { return 'None' }
    try { $n = [int64]$Speed } catch { return 'None' }
    if ($n -lt 0 -or $n -eq 4294967295) { return 'Unknown' }
    if ($n -eq 0) { return 'NonRotational' }
    return 'Rotational'
}

function Test-DiskNameMatch {
    # Cross-check used when Disk -> PhysicalDisk could not be associated natively: names must be equal or one must contain the other.
    param([string]$A, [string]$B)
    $x = (($A) -replace '\s+', ' ').Trim().ToLower()
    $y = (($B) -replace '\s+', ' ').Trim().ToLower()
    if ($x.Length -lt 4 -or $y.Length -lt 4) { return $false }
    return ($x -eq $y) -or $x.Contains($y) -or $y.Contains($x)
}

function Resolve-DiskClass {
    <#
      Input  : evidence object (DiskNumber, FriendlyName, BusType, MediaType, SpindleSpeed, SeekPenalty,
               TrimSupported, PhysicalDiskCount, RemovableVolume).
      Output : classification object (Type, Confidence, Evidence, DefaultAction, Reason ...).
      Rules  : authoritative sources vote (MediaType, SpindleSpeed, SeekPenalty, BusType=NVMe);
               names are only used to LOWER confidence, never to decide; contradictions -> Unknown/Low -> Skip.
    #>
    param($Ev)
    $bus = ConvertTo-BusTypeName $Ev.BusType
    $media = ConvertTo-MediaTypeName $Ev.MediaType
    $spin = Get-SpindleState $Ev.SpindleSpeed
    $name = "$($Ev.FriendlyName)".Trim()
    $evi = New-Object System.Collections.Generic.List[string]
    $rot = 0; $non = 0; $scm = $false
    $evi.Add("BusType=$bus")

    switch ($media) {
        'HDD' { $rot++; $evi.Add('MediaType=HDD -> rotational') }
        'SSD' { $non++; $evi.Add('MediaType=SSD -> non-rotational') }
        'SCM' { $scm = $true; $evi.Add('MediaType=SCM') }
        default { $evi.Add("MediaType=$media (no information)") }
    }
    switch ($spin) {
        'Rotational' { $rot++; $evi.Add("SpindleSpeed=$($Ev.SpindleSpeed) -> rotational") }
        'NonRotational' { $non++; $evi.Add('SpindleSpeed=0 -> non-rotational') }
        'Unknown' { $evi.Add("SpindleSpeed=$($Ev.SpindleSpeed) -> UNKNOWN (0xFFFFFFFF), ignored") }
        default { $evi.Add('SpindleSpeed=n/a') }
    }
    if ($null -ne $Ev.SeekPenalty) {
        if ($Ev.SeekPenalty) { $rot++; $evi.Add('IOCTL SeekPenalty=true -> rotational') } else { $non++; $evi.Add('IOCTL SeekPenalty=false -> non-rotational') }
    } else { $evi.Add('IOCTL SeekPenalty=n/a') }
    if ($null -ne $Ev.TrimSupported) { $evi.Add("IOCTL Trim=$($Ev.TrimSupported)") } else { $evi.Add('IOCTL Trim=n/a') }
    if ($bus -eq 'NVMe') { $non++; $evi.Add('BusType=NVMe -> never rotational') }

    $type = 'Unknown'; $conf = 'Low'; $external = $false; $removable = [bool]$Ev.RemovableVolume
    $abstract = @('RAID', 'Storage Spaces', 'Virtual', 'File Backed Virtual', 'iSCSI', 'Fibre Channel')
    $virtName = ($name -match '(?i)\bVirtual\b|VMware|QEMU|VBOX|Hyper-V|Msft ')

    if ($abstract -contains $bus -or $virtName -or [int]$Ev.PhysicalDiskCount -gt 1) {
        $type = 'RAID/Virtuel'; $conf = 'High'
        $evi.Add('Abstract/virtual disk (RAID, Spaces, VHD, VM or several physical disks)')
    } elseif ($bus -eq 'SCM' -or $scm) {
        $type = 'SCM'; $conf = 'High'
    } elseif ($bus -eq 'SD' -or $bus -eq 'MMC' -or $bus -eq 'UFS') {
        $type = 'USB-Flash'; $conf = 'High'; $external = $true; $removable = $true
    } elseif ($bus -eq 'USB') {
        $external = $true
        if ($rot -gt 0 -and $non -eq 0) { $type = 'USB-HDD'; $conf = if ($rot -ge 2) { 'High' } else { 'Medium' } }
        elseif ($non -gt 0 -and $rot -eq 0) {
            $type = if ($removable) { 'USB-Flash' } else { 'USB-SSD' }
            $conf = if ($non -ge 2) { 'High' } else { 'Medium' }
        } else { $evi.Add('No usable evidence or contradiction -> Unknown') }
    } else {
        if ($bus -eq 'NVMe' -and $rot -eq 0) { $type = 'NVMe-SSD'; $conf = 'High' }
        elseif ($rot -gt 0 -and $non -eq 0) { $type = 'HDD'; $conf = if ($rot -ge 2) { 'High' } else { 'Medium' } }
        elseif ($non -gt 0 -and $rot -eq 0) { $type = 'SATA-SSD'; $conf = if ($non -ge 2) { 'High' } else { 'Medium' } }
        elseif ($rot -gt 0 -and $non -gt 0) { $evi.Add('CONTRADICTION between sources -> Unknown') }
        else { $evi.Add('No usable evidence -> Unknown') }
    }

    # Names only LOWER the confidence (never decide)
    $hintSsd = ($name -match '(?i)\b(SSD|NVMe|Solid[\s-]?State)\b|M\.2')
    $hintHdd = ($name -match '(?i)\bHDD\b|^ST\d{3,}[A-Z]{2}\d+')
    $isSsdType = @('NVMe-SSD', 'SATA-SSD', 'USB-SSD') -contains $type
    if (($isSsdType -and $hintHdd) -or ($type -in @('HDD', 'USB-HDD') -and $hintSsd)) {
        $evi.Add("Model name '$name' contradicts the decision -> confidence lowered")
        $conf = if ($conf -eq 'High') { 'Medium' } else { 'Low' }
    }

    $action = 'Skip'; $reason = ''
    switch ($type) {
        'NVMe-SSD' { $action = 'ReTrim'; $reason = 'NVMe SSD: ReTrim' }
        'SATA-SSD' { $action = 'ReTrim'; $reason = 'SSD: ReTrim' }
        'HDD' { $action = 'Defrag'; $reason = 'Rotational disk positively identified: Defrag' }
        'USB-HDD' { $action = if ($conf -eq 'High') { 'Defrag' } else { 'Skip' }; $reason = if ($conf -eq 'High') { 'External rotational disk (needs -AllowExternalDefrag)' } else { 'External disk: confidence below High' } }
        'USB-SSD' { $action = if ($Ev.TrimSupported -eq $true) { 'ReTrim' } else { 'Skip' }; $reason = if ($Ev.TrimSupported -eq $true) { 'External SSD with detected TRIM: ReTrim' } else { 'External SSD without detected TRIM support' } }
        'USB-Flash' { $reason = 'Removable flash media: never optimized' }
        'SCM' { $reason = 'Storage class memory: not handled' }
        'RAID/Virtuel' { $reason = 'Abstract/virtual disk: physical media cannot be resolved reliably' }
        default { $reason = 'Disk type could not be determined reliably' }
    }
    if ($conf -eq 'Low' -and $action -ne 'Skip') { $action = 'Skip'; $reason = "Confidence Low: $reason -> skipped" }
    if ($type -in @('NVMe-SSD', 'SATA-SSD') -and $Ev.TrimSupported -eq $false -and $action -eq 'ReTrim') { $action = 'Skip'; $reason = 'Device reports TRIM unsupported' }

    return [PSCustomObject]@{
        DiskNumber = $Ev.DiskNumber; Name = $name; Type = $type; Confidence = $conf
        BusType = $bus; MediaType = $media; Spindle = $spin; SeekPenalty = $Ev.SeekPenalty; TrimSupported = $Ev.TrimSupported
        External = $external; Removable = $removable; Evidence = @($evi.ToArray())
        Action = $action; Reason = $reason
    }
}

function Get-OptimizationPlan {
    # Per-volume decision. Action: ReTrim | Defrag | Skip ; Level: OK | WARN | SKIP
    param($Class, $Volume, $GlobalTrim, [bool]$AllowExternalDefrag = $false)
    function New-Plan([string]$Action, [string]$Reason, [string]$Level) { [PSCustomObject]@{ Action = $Action; Reason = $Reason; Level = $Level } }
    if ($Volume.DriveType -ne 'Fixed') { return (New-Plan 'Skip' "Not a fixed local volume ($($Volume.DriveType))" 'SKIP') }
    if ($Volume.LockState -eq 'Locked') { return (New-Plan 'Skip' 'BitLocker volume is locked' 'SKIP') }
    $fs = "$($Volume.FileSystem)"
    if ($fs -eq '') { return (New-Plan 'Skip' 'No readable file system (unformatted or locked)' 'SKIP') }
    if ($fs -eq 'ReFS') { return (New-Plan 'Skip' 'ReFS: defragmentation not applicable' 'SKIP') }
    if ($fs -ne 'NTFS') { return (New-Plan 'Skip' "File system $fs not handled (NTFS only)" 'SKIP') }
    if ($Volume.IsReadOnly -eq $true) { return (New-Plan 'Skip' 'Volume is read-only' 'SKIP') }
    if ($null -eq $Class) { return (New-Plan 'Skip' 'Disk could not be classified' 'SKIP') }
    $trimOff = ($null -ne $GlobalTrim -and $GlobalTrim.Ntfs -eq 1)
    switch ($Class.Type) {
        { $_ -in @('NVMe-SSD', 'SATA-SSD') } {
            if ($Class.Action -ne 'ReTrim') { return (New-Plan 'Skip' $Class.Reason 'SKIP') }
            if ($trimOff) { return (New-Plan 'Skip' 'TRIM is disabled globally (DisableDeleteNotify=1); enable with: fsutil behavior set DisableDeleteNotify 0' 'WARN') }
            return (New-Plan 'ReTrim' 'SSD: ReTrim' 'OK')
        }
        'USB-SSD' {
            if ($Class.Action -ne 'ReTrim') { return (New-Plan 'Skip' $Class.Reason 'SKIP') }
            if ($trimOff) { return (New-Plan 'Skip' 'TRIM is disabled globally (DisableDeleteNotify=1)' 'WARN') }
            return (New-Plan 'ReTrim' 'External SSD with TRIM detected: ReTrim' 'OK')
        }
        { $_ -in @('HDD', 'USB-HDD') } {
            if ($Class.Type -eq 'USB-HDD') {
                if (-not $AllowExternalDefrag) { return (New-Plan 'Skip' 'External HDD: defragmentation needs -AllowExternalDefrag' 'SKIP') }
                if ($Class.Confidence -ne 'High') { return (New-Plan 'Skip' 'External HDD: confidence below High' 'SKIP') }
            } elseif ($Class.Action -ne 'Defrag') { return (New-Plan 'Skip' $Class.Reason 'SKIP') }
            if ($Volume.Size -gt 0 -and ($Volume.SizeRemaining / $Volume.Size) -lt 0.15) {
                return (New-Plan 'Skip' 'Less than 15% free space: Windows defragmentation would be incomplete (threshold to verify)' 'SKIP')
            }
            return (New-Plan 'Defrag' 'Rotational disk positively identified: Defrag' 'OK')
        }
        default { return (New-Plan 'Skip' $Class.Reason 'SKIP') }
    }
}

# ── Score (single source: $Script:Sante) ─────────────────────────
function Get-SanteSummary {
    param($Health, $Results)
    $m = @{ HC = 15; HM = 5; HU = 2; SE = 10; SW = 3; SU = 4 }
    $hc = @($Health | Where-Object { $_.St -eq 'CRITICAL' }).Count
    $hm = @($Health | Where-Object { $_.St -eq 'MEDIUM' }).Count
    $hu = @($Health | Where-Object { $_.St -eq 'UNKNOWN' }).Count
    $hg = @($Health | Where-Object { $_.St -eq 'GOOD' }).Count
    $steps = @($Results | Where-Object { $_.Sec -ne 'Health' -and $_.Sec -ne 'Report' })
    $se = @($steps | Where-Object { $_.St -eq 'ERROR' }).Count
    $sw = @($steps | Where-Object { $_.St -eq 'WARN' }).Count
    $su = @($steps | Where-Object { $_.St -eq 'UNKNOWN' }).Count
    $so = @($steps | Where-Object { $_.St -eq 'OK' }).Count
    $sk = @($steps | Where-Object { $_.St -eq 'SKIP' }).Count
    $score = 100 - ($hc * $m.HC) - ($hm * $m.HM) - ($hu * $m.HU) - ($se * $m.SE) - ($sw * $m.SW) - ($su * $m.SU)
    $score = [math]::Max(0, [math]::Min(100, $score))
    $label = 'GOOD'
    if ($hc -gt 0 -or $score -lt 60) { $label = 'CRITICAL' }
    elseif (($hm + $hu + $se + $sw + $su) -gt 0 -or $score -lt 90) { $label = 'MEDIUM' }
    return [PSCustomObject]@{
        Score = [int]$score; Label = $label
        Good = $hg; Medium = $hm; Critical = $hc; Unknown = $hu
        StepsOk = $so; StepsWarn = $sw; StepsError = $se; StepsUnknown = $su; StepsSkip = $sk
        Model = 'start 100; Health: CRITICAL -15, MEDIUM -5, UNKNOWN -2; steps: ERROR -10, WARN -3, UNKNOWN -4; SKIP 0. CRITICAL if any CRITICAL or score<60; MEDIUM if any non-OK item or score<90.'
    }
}


# ════════════════════════════════════════════════════════════════
#  CONSOLE VISUAL COMPONENTS  (single color: blue)
# ════════════════════════════════════════════════════════════════
$Script:BC = 'Cyan'

function Initialize-ConsoleLayout {
    # Tries to widen the window; otherwise shrinks the frames to the real width (min 70).
    if ($Silent) { return }
    try {
        $ui  = $Host.UI.RawUI
        $buf = $ui.BufferSize
        if ($buf.Width -lt 102) {
            $ui.BufferSize = New-Object System.Management.Automation.Host.Size(102, $buf.Height)
            $win = $ui.WindowSize
            $ui.WindowSize = New-Object System.Management.Automation.Host.Size([math]::Min(102, $ui.MaxWindowSize.Width), $win.Height)
        }
        $avail = $ui.WindowSize.Width - 6
        if ($avail -lt 94) { $Script:W = [math]::Max(70, $avail) }
    } catch { Write-Log "Console resize not possible: $($_.Exception.Message)" 'WARN' }
}

function Write-BoxTop   { wc "  ╔$('═'*$Script:W)╗" $Script:BC }
function Write-BoxBot   { wc "  ╚$('═'*$Script:W)╝" $Script:BC }
function Write-BoxSep   { wc "  ╠$('═'*$Script:W)╣" $Script:BC }
function Write-BoxThin  { wc "  ╟$('─'*$Script:W)╢" $Script:BC }
function Write-BoxEmpty { wc "  ║$(' '*$Script:W)║" $Script:BC }

function Format-Fit {
    param([string]$Txt, [int]$Max)
    $Txt = Remove-ControlChars $Txt
    if ($Max -lt 4) { return '' }
    if ($Txt.Length -gt $Max) { return $Txt.Substring(0, $Max - 3) + '...' }
    return $Txt
}

function Write-BoxLine {
    param([string]$Txt, [string]$c = 'White')
    $Txt = Format-Fit $Txt ($Script:W - 4)
    wc "  ║  " Cyan -n
    wc "$($Txt.PadRight($Script:W - 4))" $c -n
    wc "  ║" Cyan
}

function Write-BoxTitle {
    param([string]$Txt, [string]$c = 'White')
    $pad = [math]::Max(0, $Script:W - $Txt.Length)
    $l   = [math]::Floor($pad / 2)
    $r   = $pad - $l
    wc "  ║$(' '*$l)" Cyan -n
    wc $Txt $c -n
    wc "$(' '*$r)║" Cyan
}

function Write-Section {
    param([string]$Title, [string]$Icon = '>>')
    $Script:CurrentStep++
    $pct  = if ($Script:TotalSteps -gt 0) { [math]::Round($Script:CurrentStep / $Script:TotalSteps * 100) } else { 0 }
    $bar  = New-Bar $pct 28
    $step = "Step $($Script:CurrentStep) / $($Script:TotalSteps)"
    wc ""
    wc "  ╔$('═' * $Script:W)╗" Cyan
    $titreStr = "  $Icon  $($Title.ToUpper())"
    $rPad     = [math]::Max(0, $Script:W - $titreStr.Length)
    wc "  ║" Cyan -n
    wh $titreStr -ForegroundColor White -NoNewline
    wc "$(' ' * $rPad)║" Cyan
    wc "  ╟$('─' * $Script:W)╢" Cyan
    $pctColor = if ($pct -lt 40) { 'DarkCyan' } elseif ($pct -lt 80) { 'Cyan' } else { 'Green' }
    $prog     = "  $step   [$bar]"
    $pctTxt   = "  $pct%"
    $rPad2    = [math]::Max(0, $Script:W - $prog.Length - $pctTxt.Length)
    wc "  ║" Cyan -n
    wc $prog DarkGray -n
    wc $pctTxt $pctColor -n
    wc "$(' ' * $rPad2)║" Cyan
    wc "  ╚$('═' * $Script:W)╝" Cyan
}

function Get-StatusStyle {
    param([string]$St)
    switch ($St) {
        'OK'      { return @{ Bg = 'DarkGreen';   Fc = 'Green';    Tag = ' OK ' } }
        'WARN'    { return @{ Bg = 'DarkYellow';  Fc = 'Yellow';   Tag = 'WARN' } }
        'ERROR'   { return @{ Bg = 'DarkRed';     Fc = 'Red';      Tag = 'ERR ' } }
        'SKIP'    { return @{ Bg = 'DarkGray';    Fc = 'DarkGray'; Tag = 'SKIP' } }
        'UNKNOWN' { return @{ Bg = 'DarkMagenta'; Fc = 'Magenta';  Tag = ' ?? ' } }
        default   { return @{ Bg = 'DarkBlue';    Fc = 'Gray';     Tag = ' -- ' } }
    }
}

function Write-StepLine {
    param([string]$Label, [string]$Val, [string]$St = 'INFO')
    $s = Get-StatusStyle $St
    $Label = Format-Fit $Label 40
    $Val   = Format-Fit $Val ([math]::Max(20, $Script:W - 44))
    $lp = $Label.PadRight(42, '.')
    wc "    $lp" DarkGray -n
    wc " " White -n
    wh " $($s.Tag) " -ForegroundColor White -BackgroundColor $s.Bg -NoNewline
    wh "  $Val" -ForegroundColor $s.Fc
}

function Write-Info {
    param([string]$Txt)
    wc "    $Txt" DarkGray
    Write-Log $Txt 'INFO'
}

function Write-BoxDetailLine {
    param([string]$Op, [string]$Det, [string]$St)
    $s = Get-StatusStyle $St
    $opW  = 28
    $detW = [math]::Max(4, $Script:W - 40)
    $Op  = (Format-Fit $Op $opW).PadRight($opW)
    $Det = (Format-Fit $Det $detW).PadRight($detW)
    wc "  ║  " Cyan -n
    wh " $($s.Tag) " -ForegroundColor White -BackgroundColor $s.Bg -NoNewline
    wh "  $Op  " -ForegroundColor DarkGray -NoNewline
    wh $Det -ForegroundColor $s.Fc -NoNewline
    wh "║" -ForegroundColor Cyan
}

function Write-BoxSectionSep {
    param([string]$Title)
    $txt  = "  ── $Title "
    $fill = [math]::Max(0, $Script:W - $txt.Length)
    wc "  ║" Cyan -n
    wc $txt Cyan -n
    wc "$('─' * $fill)║" Cyan
}

function Write-Banner {
    Initialize-ConsoleLayout
    wc ""
    wc "  ╔$('═' * $Script:W)╗" Cyan
    wc "  ║$(' ' * $Script:W)║" Cyan
    wc "  ║         " Cyan -n
    wh "███████╗██████╗ ██╗ ██████╗██╗   ██╗ ██████╗██╗  ██╗███████╗ ██████╗██╗  ██╗" -ForegroundColor Cyan -NoNewline
    wc "         ║" Cyan
    wc "  ║         " Cyan -n
    wh "██╔════╝██╔══██╗██║██╔════╝╚██╗ ██╔╝██╔════╝██║  ██║██╔════╝██╔════╝██║ ██╔╝" -ForegroundColor Cyan -NoNewline
    wc "         ║" Cyan
    wc "  ║         " Cyan -n
    wh "███████╗██████╔╝██║██║      ╚████╔╝ ██║     ███████║█████╗  ██║     █████╔╝ " -ForegroundColor Cyan -NoNewline
    wc "         ║" Cyan
    wc "  ║         " Cyan -n
    wh "╚════██║██╔═══╝ ██║██║       ╚██╔╝  ██║     ██╔══██║██╔══╝  ██║     ██╔═██╗ " -ForegroundColor DarkCyan -NoNewline
    wc "         ║" Cyan
    wc "  ║         " Cyan -n
    wh "███████║██║     ██║╚██████╗   ██║   ╚██████╗██║  ██║███████╗╚██████╗██║  ██╗" -ForegroundColor DarkCyan -NoNewline
    wc "         ║" Cyan
    wc "  ║         " Cyan -n
    wh "╚══════╝╚═╝     ╚═╝ ╚═════╝   ╚═╝    ╚═════╝╚═╝  ╚═╝╚══════╝ ╚═════╝╚═╝  ╚═╝" -ForegroundColor DarkCyan -NoNewline
    wc "         ║" Cyan
    wc "  ║$(' ' * $Script:W)║" Cyan
    # Colored subtitle: "by Nephren" in cyan, dashes in gray, version in white
    wc "  ║$(' ' * $Script:W)║" Cyan
    $subL = "  by "
    $subA = "Nephren"
    $subM = "  ──  Maintenance Windows 11  ──  "
    $subV = "v$($Script:Version)"
    $subFull = $subL + $subA + $subM + $subV
    $subPad  = [math]::Max(0, $Script:W - $subFull.Length)
    $subLp   = [math]::Floor($subPad / 2)
    $subRp   = $subPad - $subLp
    wc "  ║$(' ' * $subLp)" Cyan -n
    wc $subL DarkGray -n
    wc $subA Cyan -n
    wc $subM DarkGray -n
    wc $subV White -n
    wc "$(' ' * $subRp)║" Cyan
    wc "  ║$(' ' * $Script:W)║" Cyan
    wc "  ╠$('═' * $Script:W)╣" Cyan
    $date  = Get-Date -Format 'dd/MM/yyyy'
    $time = Get-Date -Format 'HH:mm:ss'
    $info  = "  Started on $date at $time   |   $env:USERNAME @ $env:COMPUTERNAME"
    $rInfo = [math]::Max(0, $Script:W - $info.Length)
    wc "  ║" Cyan -n
    wc "$info$(' ' * $rInfo)" DarkGray -n
    wc "║" Cyan
    wc "  ╚$('═' * $Script:W)╝" Cyan
}


# ════════════════════════════════════════════════════════════════
#  DATA COLLECTION (CIM cache, storage inventory, disk evidence)
# ════════════════════════════════════════════════════════════════

function Get-CachedCim {
    # One query per class for the whole run (callers wrap the result in @()).
    param([string]$Class, [string]$Namespace = 'root/cimv2', [string[]]$Property)
    $key = "$Namespace|$Class"
    if ($Script:CimCache.ContainsKey($key)) { return $Script:CimCache[$key] }
    $p = @{ ClassName = $Class; Namespace = $Namespace; ErrorAction = 'Stop' }
    if ($Property) { $p['Property'] = $Property }
    $val = @(Get-CimInstance @p)
    $Script:CimCache[$key] = $val
    return $val
}

function Initialize-NativeDiskQuery {
    # IOCTL_STORAGE_QUERY_PROPERTY (seek penalty / TRIM): what Windows itself uses. Needs no admin rights (access 0).
    if ('SpicyDiskQuery' -as [type]) { return $true }
    $src = @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class SpicyDiskQuery {
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool DeviceIoControl(SafeFileHandle hDevice, uint dwIoControlCode, byte[] lpInBuffer, int nInBufferSize, byte[] lpOutBuffer, int nOutBufferSize, out int lpBytesReturned, IntPtr lpOverlapped);
    // propertyId: 7 = StorageDeviceSeekPenaltyProperty, 8 = StorageDeviceTrimProperty
    // returns 1 = true, 0 = false, -1 = query failed, -2 = device could not be opened
    public static int QueryFlag(int diskNumber, int propertyId) {
        using (SafeFileHandle h = CreateFile(@"\\.\PhysicalDrive" + diskNumber, 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
            if (h.IsInvalid) return -2;
            byte[] q = new byte[12];
            BitConverter.GetBytes(propertyId).CopyTo(q, 0);
            BitConverter.GetBytes(0).CopyTo(q, 4);
            byte[] o = new byte[16];
            int ret;
            if (!DeviceIoControl(h, 0x2D1400, q, q.Length, o, o.Length, out ret, IntPtr.Zero)) return -1;
            if (ret < 9) return -1;
            return o[8] != 0 ? 1 : 0;
        }
    }
}
'@
    try { Add-Type -TypeDefinition $src -ErrorAction Stop; return $true } catch { Write-Log "Native disk query unavailable: $($_.Exception.Message)" 'WARN'; return $false }
}

function Get-DiskEvidence {
    param([int]$DiskNumber)
    $ev = [ordered]@{ DiskNumber = $DiskNumber; FriendlyName = ''; BusType = ''; MediaType = ''; SpindleSpeed = $null; SeekPenalty = $null; TrimSupported = $null; PhysicalDiskCount = 0; RemovableVolume = $false; Errors = @() }
    $errs = New-Object System.Collections.Generic.List[string]
    $serial = ''
    try {
        $d = Get-Disk -Number $DiskNumber -ErrorAction Stop
        $ev.FriendlyName = "$($d.FriendlyName)".Trim(); $ev.BusType = "$($d.BusType)"; $serial = "$($d.SerialNumber)".Trim()
    } catch { $errs.Add("Get-Disk: $($_.Exception.Message)") }

    # 1) native association Disk -> PhysicalDisk
    $pds = @()
    try { $pds = @(Get-Disk -Number $DiskNumber -ErrorAction Stop | Get-PhysicalDisk -ErrorAction Stop) } catch { $errs.Add("Disk->PhysicalDisk: $($_.Exception.Message)") }
    if ($pds.Count -eq 0) {
        try {
            $cand = @(Get-PhysicalDisk -ErrorAction Stop | Where-Object { "$($_.DeviceId)" -eq "$DiskNumber" })
            if ($cand.Count -eq 1) {
                # DeviceId == disk number is NOT guaranteed: accept only with an independent confirmation (serial or name).
                $ps = "$($cand[0].SerialNumber)".Trim()
                $serialOk = ($serial -and $ps -and $serial -eq $ps)
                $nameOk = Test-DiskNameMatch $ev.FriendlyName "$($cand[0].FriendlyName)"
                $serialConflict = ($serial -and $ps -and $serial -ne $ps)
                if (-not $serialConflict -and ($serialOk -or $nameOk)) { $pds = $cand; $errs.Add("PhysicalDisk matched by DeviceId and confirmed by $(if ($serialOk) { 'serial number' } else { 'name' })") }
                else { $errs.Add('PhysicalDisk DeviceId match REJECTED: serial number conflicts or nothing confirms it (MediaType/SpindleSpeed ignored)') }
            }
        } catch { $errs.Add("Get-PhysicalDisk: $($_.Exception.Message)") }
    }
    $ev.PhysicalDiskCount = $pds.Count
    if ($pds.Count -eq 1) {
        $ev.MediaType = "$($pds[0].MediaType)"
        $ev.SpindleSpeed = $pds[0].SpindleSpeed
        if (-not $ev.BusType) { $ev.BusType = "$($pds[0].BusType)" }
        if (-not $ev.FriendlyName) { $ev.FriendlyName = "$($pds[0].FriendlyName)".Trim() }
    }

    # 2) IOCTL: seek penalty + TRIM
    if (Initialize-NativeDiskQuery) {
        try {
            $sp = [SpicyDiskQuery]::QueryFlag($DiskNumber, 7)
            if ($sp -ge 0) { $ev.SeekPenalty = [bool]$sp } else { $errs.Add("IOCTL seek penalty unavailable ($sp)") }
            $tr = [SpicyDiskQuery]::QueryFlag($DiskNumber, 8)
            if ($tr -ge 0) { $ev.TrimSupported = [bool]$tr } else { $errs.Add("IOCTL trim unavailable ($tr)") }
        } catch { $errs.Add("IOCTL: $($_.Exception.Message)") }
    }
    $ev.Errors = @($errs.ToArray())
    return [PSCustomObject]$ev
}

function Get-DiskClassByNumber {
    param([int]$DiskNumber, [bool]$RemovableVolume = $false)
    $key = "$DiskNumber"
    if ($Script:DiskClassCache.ContainsKey($key)) { return $Script:DiskClassCache[$key] }
    $ev = Get-DiskEvidence -DiskNumber $DiskNumber
    $ev.RemovableVolume = $RemovableVolume
    $cls = Resolve-DiskClass $ev
    $cls | Add-Member -NotePropertyName CollectionNotes -NotePropertyValue @($ev.Errors) -Force
    $Script:DiskClassCache[$key] = $cls
    Write-Log "Disk $DiskNumber [$($cls.Name)] -> $($cls.Type) / $($cls.Confidence) / $($cls.Action) :: $($cls.Reason) :: $($cls.Evidence -join '; ')" 'INFO'
    return $cls
}

function Get-DiskType {
    # Kept name: now returns the full classification OBJECT for the physical disk behind a drive letter (cached per disk number).
    param([string]$DriveLetter)
    $inv = @(Get-VolumeInventory | Where-Object { $_.DriveLetter -eq $DriveLetter })
    if ($inv.Count -eq 0 -or $null -eq $inv[0].DiskNumber) { return $null }
    return $inv[0].Class
}

function Get-VolumeLockState {
    param([string]$DriveLetter)
    try {
        $bv = Get-CimInstance -Namespace 'root/CIMV2/Security/MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter "DriveLetter='${DriveLetter}:'" -ErrorAction Stop
        if (-not $bv) { return 'NotEncrypted' }
        $r = Invoke-CimMethod -InputObject $bv -MethodName GetLockStatus -ErrorAction Stop
        if ($r.LockStatus -eq 1) { return 'Locked' }
        if ($r.LockStatus -eq 0) { return 'Unlocked' }
    } catch { Write-Log "Lock state of ${DriveLetter}: unknown ($($_.Exception.Message))" 'INFO' }
    return 'Unknown'
}

function Get-VolumeInventory {
    # Every lettered volume with real size, with its disk classification and optimization plan (cached).
    if ($null -ne $Script:Inventory) { return $Script:Inventory }
    $list = New-Object System.Collections.Generic.List[object]
    $Script:GlobalTrim = $null
    try {
        $f = Invoke-NativeCapture (Get-SystemExe 'fsutil.exe') 'behavior query DisableDeleteNotify' 30
        if ($f.ExitCode -eq 0) { $Script:GlobalTrim = Get-TrimGlobalState $f.Text }
    } catch { Write-Log "fsutil: $($_.Exception.Message)" 'WARN' }
    $vols = @()
    try { $vols = @(Get-Volume -ErrorAction Stop | Where-Object { $_.DriveLetter -and $_.Size -gt 0 }) } catch { Write-Log "Get-Volume failed: $($_.Exception.Message)" 'ERROR' }
    foreach ($v in $vols) {
        $letter = "$($v.DriveLetter)"
        $diskNum = $null; $ro = $null
        try {
            $part = @(Get-Partition -DriveLetter $letter -ErrorAction Stop)[0]
            $diskNum = [int]$part.DiskNumber; $ro = [bool]$part.IsReadOnly
        } catch { Write-Log "Get-Partition ${letter}: $($_.Exception.Message)" 'WARN' }
        $lock = if ($v.DriveType -eq 'Fixed') { Get-VolumeLockState $letter } else { 'NotChecked' }
        $cls = $null
        if ($null -ne $diskNum) {
            try { $cls = Get-DiskClassByNumber -DiskNumber $diskNum -RemovableVolume ($v.DriveType -eq 'Removable') } catch { Write-Log "Classification of disk ${diskNum}: $($_.Exception.Message)" 'ERROR' }
        }
        $o = [PSCustomObject]@{
            DriveLetter = $letter; Label = "$($v.FileSystemLabel)"; FileSystem = "$($v.FileSystem)"; DriveType = "$($v.DriveType)"
            Size = [int64]$v.Size; SizeRemaining = [int64]$v.SizeRemaining; HealthStatus = "$($v.HealthStatus)"
            DiskNumber = $diskNum; IsReadOnly = $ro; LockState = $lock; Class = $cls; Plan = $null
        }
        $o.Plan = Get-OptimizationPlan $cls $o $Script:GlobalTrim ([bool]$AllowExternalDefrag)
        $list.Add($o)
    }
    $Script:Inventory = @($list.ToArray())
    return $Script:Inventory
}

# ── GPU ──────────────────────────────────────────────────────────
function Get-GpuVramBytes {
    # Win32_VideoController.AdapterRAM is a uint32 (capped at 4 GB): read the 64-bit value from the display class key instead.
    # v7.3.3 used Get-ChildItem on the class key: the registry provider opens EVERY subkey and failed with "access denied"
    # (seen on the real run). Each subkey is now opened individually through the .NET API.
    param([string]$AdapterName, [string]$PnpId)
    $base = 'SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    $root = $null
    try {
        $root = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($base)
        if ($null -eq $root) { return 0 }
        foreach ($name in $root.GetSubKeyNames()) {
            if ($name -notmatch '^\d{4}$') { continue }
            $k = $null
            try {
                $k = $root.OpenSubKey($name)
                if ($null -eq $k) { continue }
                $desc = "$($k.GetValue('DriverDesc'))".Trim()
                $mdid = "$($k.GetValue('MatchingDeviceId'))".ToLower()
                $match = ($desc -and $desc -eq $AdapterName.Trim()) -or ($mdid -and $PnpId -and $PnpId.ToLower().Contains($mdid))
                if (-not $match) { continue }
                $q = $k.GetValue('HardwareInformation.qwMemorySize')
                if ($null -eq $q) { return 0 }
                if ($q -is [byte[]]) { return [int64][BitConverter]::ToUInt64($q, 0) }
                return [int64]$q
            } catch { Write-Log "GPU registry subkey $name skipped: $($_.Exception.Message)" 'INFO' }
            finally { if ($null -ne $k) { $k.Close() } }
        }
    } catch { Write-Log "GPU VRAM registry read failed: $($_.Exception.Message)" 'WARN' }
    finally { if ($null -ne $root) { $root.Close() } }
    return 0
}

function Get-GpuList {
    if ($null -ne $Script:GpuCache) { return $Script:GpuCache }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($g in @(Get-CachedCim 'Win32_VideoController')) {
        $n = "$($g.Name)".Trim()
        if (-not $n -or $n -match 'Basic|Generic|Remote|Virtual|Hyper-V|Mirror|Citrix|Indirect') { continue }
        $kind = if ($n -match 'Intel.*(HD|UHD|Iris|Graphics)|Radeon.*Graphics$|Vega.*Graphics|Radeon\(TM\) Graphics') { 'Integrated' } elseif ($n -match 'NVIDIA|GeForce|RTX|GTX|Quadro|Radeon (RX|Pro)|Arc') { 'Discrete' } else { 'Unknown' }
        $vb = Get-GpuVramBytes $n "$($g.PNPDeviceID)"
        $vram = if ($vb -gt 0 -and $kind -eq 'Integrated') { "shared system memory ($([math]::Round($vb / 1GB, 1)) GB reported)" }
        elseif ($vb -gt 0) { "$([math]::Round($vb / 1GB, 1)) GB" }
        elseif ($kind -eq 'Integrated') { 'shared system memory' }
        elseif ($g.AdapterRAM -ge 4294967295) { '>= 4 GB (WMI cap)' }
        elseif ($g.AdapterRAM -gt 0) { "$([math]::Round($g.AdapterRAM / 1GB, 1)) GB" } else { 'N/A' }
        $res = if ($g.CurrentHorizontalResolution) { "$($g.CurrentHorizontalResolution)x$($g.CurrentVerticalResolution) @ $($g.CurrentRefreshRate)Hz" } else { '' }
        $out.Add([PSCustomObject]@{ Name = $n; Kind = $kind; Vram = $vram; Resolution = $res; Driver = "$($g.DriverVersion)"; ErrorCode = [int]$g.ConfigManagerErrorCode; Status = "$($g.Status)" })
    }
    $Script:GpuCache = @($out.ToArray())
    return $Script:GpuCache
}

# ── Network ──────────────────────────────────────────────────────
function Get-DefaultGateway {
    # Effective metric = RouteMetric + InterfaceMetric, restricted to adapters that are Up.
    try {
        $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop | Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' })
        $best = $null; $bestM = [int]::MaxValue
        foreach ($r in $routes) {
            $a = @(Get-NetAdapter -InterfaceIndex $r.InterfaceIndex -ErrorAction SilentlyContinue)
            if ($a.Count -eq 0 -or $a[0].Status -ne 'Up') { continue }
            $im = 0
            $ifc = @(Get-NetIPInterface -InterfaceIndex $r.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
            if ($ifc.Count -gt 0) { $im = [int]$ifc[0].InterfaceMetric }
            $m = [int]$r.RouteMetric + $im
            if ($m -lt $bestM) { $bestM = $m; $best = $r }
        }
        if ($best) { return "$($best.NextHop)" }
    } catch { Write-Log "Get-NetRoute failed: $($_.Exception.Message)" 'WARN' }
    return ''
}

function Test-GatewayPing {
    # System.Net Ping: same behaviour on PS 5.1 and 7 (Test-Connection exposes ResponseTime on 5.1 but Latency on 7).
    param([string]$Address)
    $res = @{ Ok = $false; Ms = $null; Status = 'Unknown' }
    $ping = New-Object System.Net.NetworkInformation.Ping
    try {
        $times = @()
        for ($i = 0; $i -lt 3; $i++) {
            $r = $ping.Send($Address, 2000)
            $res.Status = "$($r.Status)"
            if ($r.Status -eq 'Success') { $times += [int]$r.RoundtripTime }
        }
        if ($times.Count -gt 0) { $res.Ok = $true; $res.Ms = [int][math]::Round(($times | Measure-Object -Average).Average) }
    } catch { $res.Status = $_.Exception.Message } finally { $ping.Dispose() }
    return $res
}

function Get-PendingRebootIndicators {
    $found = New-Object System.Collections.Generic.List[string]
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $found.Add('CBS\RebootPending') }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $found.Add('WindowsUpdate\RebootRequired') }
    try {
        $pfro = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction Stop).PendingFileRenameOperations
        if ($pfro) { $found.Add('PendingFileRenameOperations (often benign)') }
    } catch { Write-Log "PFRO check: $($_.Exception.Message)" 'INFO' }
    return @($found.ToArray())
}


# ════════════════════════════════════════════════════════════════
#  FASTFETCH - FULL SYSTEM INFORMATION
# ════════════════════════════════════════════════════════════════

function Write-SysInfoLine {
    param([string]$ico, [string]$key, [string]$val, [string]$vc = 'White')
    $keyPad = $key.PadRight(22)
    $icoSpace = if ($ico.Length -gt 1) { ' ' } else { '  ' }
    $prefix = "  $ico$icoSpace$keyPad  "
    $valMax = $Script:W - $prefix.Length
    $val = Format-Fit $val $valMax
    wc '  ║' Cyan -n
    wc $prefix DarkGray -n
    wc $val.PadRight($valMax) $vc -n
    wc '║' Cyan
}

function Write-SysInfoHeader {
    param([string]$Title)
    wc "  ║$("  ── $Title ".PadRight($Script:W, '─'))║" Cyan
}

function Get-CpuFrequencyMhz {
    # Win32_Processor.CurrentClockSpeed usually just repeats the base clock. The performance counter class exposes the
    # NOMINAL frequency (ProcessorFrequency) and the ratio actual/nominal (PercentProcessorPerformance, can exceed 100 with
    # turbo): current = nominal x ratio. (v7.3.3 returned the nominal value itself: throttling could never be detected.)
    try {
        $pi = @(Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop)
        if ($pi.Count -gt 0) {
            $nom = [double]$pi[0].ProcessorFrequency
            $perf = [double]$pi[0].PercentProcessorPerformance
            Write-Log "CPU perf counters: ProcessorFrequency=$nom MHz (nominal), PercentProcessorPerformance=$perf" 'INFO'
            if ($nom -gt 0 -and $perf -gt 0) { return [int][math]::Round($nom * $perf / 100) }
        }
    } catch { Write-Log "Processor performance counters unavailable: $($_.Exception.Message)" 'INFO' }
    return 0
}

function Write-SysInfo {
    wc ''
    Write-BoxTop
    Write-BoxTitle '  SYSTEM INFORMATION  ' Cyan
    Write-BoxSep

    # ── OS ───────────────────────────────────────────────────────
    try {
        $os = @(Get-CachedCim 'Win32_OperatingSystem')[0]
        $cs = @(Get-CachedCim 'Win32_ComputerSystem')[0]
        $bios = @(Get-CachedCim 'Win32_BIOS')[0]
        $up = (Get-Date) - $os.LastBootUpTime
        $upStr = "$([int]$up.TotalDays)d $($up.Hours)h $($up.Minutes)m"
        $biosDate = if ($bios.ReleaseDate) { $bios.ReleaseDate.ToString('dd/MM/yyyy') } else { 'N/A' }
        Write-SysInfoHeader 'OS & MACHINE'
        Write-SysInfoLine '►' 'OS' "$($os.Caption)" Cyan
        Write-SysInfoLine '▪' 'Build' "$($os.BuildNumber) ($($os.OSArchitecture))" Gray
        Write-SysInfoLine '▪' 'Machine' "$($cs.Manufacturer) $($cs.Model)".Trim() Gray
        Write-SysInfoLine '▪' 'BIOS' "$($bios.Manufacturer) $($bios.SMBIOSBIOSVersion) ($biosDate)" Gray
        Write-SysInfoLine '▪' 'Uptime' $upStr $(if ($up.TotalDays -gt 30) { 'Yellow' } else { 'Green' })
        Write-SysInfoLine '▪' 'User' "$env:USERNAME @ $env:COMPUTERNAME" Gray
        $Script:SysInfo['OS'] = "$($os.Caption) Build $($os.BuildNumber)"
        $Script:SysInfo['OSVersion'] = "$($os.Version)"
        $Script:SysInfo['OSLanguage'] = (Get-UICulture).Name
        $Script:SysInfo['Machine'] = "$($cs.Manufacturer) $($cs.Model)"
        $Script:SysInfo['BIOS'] = "$($bios.Manufacturer) $($bios.SMBIOSBIOSVersion)"
        $Script:SysInfo['Uptime'] = $upStr
    } catch { Write-SysInfoLine '!' 'OS' 'Unable to read' Red; Write-Log "SysInfo OS: $($_.Exception.Message)" 'ERROR' }

    # ── CPU ──────────────────────────────────────────────────────
    try {
        $cpu = @(Get-CachedCim 'Win32_Processor')[0]
        $load = if ($null -ne $cpu.LoadPercentage) { [int]$cpu.LoadPercentage } else { 0 }
        $freqMax = [math]::Round($cpu.MaxClockSpeed / 1000, 2)
        $cacheL3 = if ($cpu.L3CacheSize) { "$([math]::Round($cpu.L3CacheSize / 1024, 1)) MB" } else { 'N/A' }
        $archMap = @{ 0 = 'x86'; 5 = 'ARM'; 6 = 'Itanium'; 9 = 'x64'; 12 = 'ARM64' }
        $arch = if ($archMap[[int]$cpu.Architecture]) { $archMap[[int]$cpu.Architecture] } else { 'N/A' }
        $virt = if ($cpu.VirtualizationFirmwareEnabled) { 'Yes' } else { 'No' }
        $stc = if ($load -gt 90) { 'Red' } elseif ($load -gt 70) { 'Yellow' } else { 'Green' }
        Write-SysInfoHeader 'PROCESSOR'
        Write-SysInfoLine '►' 'CPU' $cpu.Name.Trim() Cyan
        Write-SysInfoLine '▪' 'Architecture' "$arch | Socket: $($cpu.SocketDesignation)" Gray
        Write-SysInfoLine '▪' 'Cores' "$($cpu.NumberOfCores) physical / $($cpu.NumberOfLogicalProcessors) logical" Gray
        Write-SysInfoLine '▪' 'Frequency' "$freqMax GHz max" Gray
        Write-SysInfoLine '▪' 'Cache L3' $cacheL3 Gray
        Write-SysInfoLine '▪' 'Virtualization' $virt Gray
        Write-SysInfoLine '▪' 'Load' "$load%  [$(New-Bar $load 14)]" $stc
        $Script:SysInfo['CPU'] = "$($cpu.Name.Trim()) | $($cpu.NumberOfCores)C/$($cpu.NumberOfLogicalProcessors)T | $freqMax GHz | L3: $cacheL3"
    } catch { Write-SysInfoLine '!' 'CPU' 'Unable to read' Red; Write-Log "SysInfo CPU: $($_.Exception.Message)" 'ERROR' }

    # ── GPU ──────────────────────────────────────────────────────
    try {
        $gpus = @(Get-GpuList)
        if ($gpus.Count -gt 0) {
            Write-SysInfoHeader 'GRAPHICS CARD(S)'
            foreach ($g in $gpus) {
                Write-SysInfoLine '►' 'GPU' "$($g.Name)  [$($g.Kind)]" Cyan
                Write-SysInfoLine '▪' 'VRAM / Res.' "$($g.Vram)  $($g.Resolution)".Trim() Gray
                Write-SysInfoLine '▪' 'Driver' $(if ($g.Driver) { "Drv: $($g.Driver)" } else { 'N/A' }) Gray
                $Script:SysInfo["GPU_$($g.Name)"] = "$($g.Name) | $($g.Kind) | $($g.Vram) | $($g.Resolution)"
            }
        }
    } catch { Write-Log "SysInfo GPU: $($_.Exception.Message)" 'ERROR'; Write-SysInfoLine '!' 'GPU' 'Unable to read' Red }

    # ── RAM ──────────────────────────────────────────────────────
    try {
        $os_r = @(Get-CachedCim 'Win32_OperatingSystem')[0]
        $slots = @()
        try { $slots = @(Get-CachedCim 'Win32_PhysicalMemory') } catch { Write-Log "Win32_PhysicalMemory: $($_.Exception.Message)" 'WARN' }
        $totalGB = [math]::Round($os_r.TotalVisibleMemorySize / 1MB, 1)
        $freeGB = [math]::Round($os_r.FreePhysicalMemory / 1MB, 1)
        $usedGB = [math]::Round($totalGB - $freeGB, 1)
        $pct = if ($totalGB -gt 0) { [math]::Round($usedGB / $totalGB * 100, 1) } else { 0 }
        $stc = if ($pct -gt 90) { 'Red' } elseif ($pct -gt 75) { 'Yellow' } else { 'Green' }
        $ddrMap = @{ 20 = 'DDR'; 21 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 34 = 'DDR5'; 29 = 'LPDDR3'; 30 = 'LPDDR4'; 35 = 'LPDDR5' }
        $ffMap = @{ 8 = 'DIMM'; 12 = 'SO-DIMM'; 13 = 'SRIMM'; 17 = 'FBDIMM' }
        $ramType = 'RAM'; $speed = 'N/A'; $ff = 'N/A'; $maker = 'N/A'; $mods = 'N/A'
        if ($slots.Count -gt 0) {
            if ($ddrMap[[int]$slots[0].SMBIOSMemoryType]) { $ramType = $ddrMap[[int]$slots[0].SMBIOSMemoryType] }
            $clk = if ($slots[0].ConfiguredClockSpeed) { $slots[0].ConfiguredClockSpeed } else { $slots[0].Speed }
            if ($clk) { $speed = "$clk MHz" }
            if ($ffMap[[int]$slots[0].FormFactor]) { $ff = $ffMap[[int]$slots[0].FormFactor] }
            if ($slots[0].Manufacturer) { $maker = "$($slots[0].Manufacturer)".Trim() }
            $sizes = @($slots | ForEach-Object { "$([math]::Round($_.Capacity / 1GB, 0)) GB" } | Group-Object | ForEach-Object { "$($_.Count) x $($_.Name)" })
            $mods = $sizes -join ' + '
        }
        Write-SysInfoHeader 'RAM MEMORY'
        Write-SysInfoLine '►' 'Total' "$totalGB GB  ($ramType $speed $ff)" Cyan
        Write-SysInfoLine '▪' 'Used' "$usedGB GB ($pct%)  [$(New-Bar ([int]$pct) 14)]" $stc
        Write-SysInfoLine '▪' 'Free' "$freeGB GB" Gray
        Write-SysInfoLine '▪' 'Modules' $mods Gray
        Write-SysInfoLine '▪' 'Manufacturer' $maker Gray
        $Script:SysInfo['RAM'] = "$totalGB GB $ramType $speed | $mods $ff"
    } catch { Write-SysInfoLine '!' 'RAM' 'Unable to read' Red; Write-Log "SysInfo RAM: $($_.Exception.Message)" 'ERROR' }

    # ── STORAGE ──────────────────────────────────────────────────
    try {
        $vols = @(Get-VolumeInventory)
        if ($vols.Count -gt 0) {
            Write-SysInfoHeader 'STORAGE'
            foreach ($v in $vols) {
                $free = [math]::Round($v.SizeRemaining / 1GB, 1); $total = [math]::Round($v.Size / 1GB, 1)
                $used = [math]::Round($total - $free, 1)
                $pctUsed = if ($total -gt 0) { [math]::Round($used / $total * 100, 1) } else { 0 }
                $pctFree = [math]::Round(100 - $pctUsed, 1)
                $stcD = if ($pctFree -lt 10) { 'Red' } elseif ($pctFree -lt 20) { 'Yellow' } else { 'Green' }
                $lbl = if ($v.Label) { $v.Label } else { 'Volume' }
                $fs = if ($v.FileSystem) { $v.FileSystem } else { 'N/A' }
                $c = $v.Class
                $dName = if ($c -and $c.Name) { $c.Name } else { 'N/A' }
                $dDesc = if ($c) { "$($c.Type) · $($c.BusType) · conf. $($c.Confidence)" } else { 'not classified' }
                Write-SysInfoLine '►' "$($v.DriveLetter): $lbl" "$dName  [$dDesc]" Cyan
                Write-SysInfoLine '▪' '  Space' "$used GB / $total GB  [$(New-Bar ([int]$pctUsed) 14)]  ($pctFree% free)" $stcD
                Write-SysInfoLine '▪' '  Health / FS' "$($v.HealthStatus)  ·  $fs  ·  Optim: $($v.Plan.Action)" $(if ($v.HealthStatus -eq 'Healthy') { 'Green' } elseif ($v.HealthStatus -eq 'Warning') { 'Yellow' } else { 'Gray' })
                $Script:SysInfo["Disk_$($v.DriveLetter)"] = "$dName | $dDesc | $total GB | $pctFree% free | $($v.HealthStatus) | $($v.Plan.Action)"
            }
        }
    } catch { Write-SysInfoLine '!' 'Disks' 'Unable to read' Red; Write-Log "SysInfo Storage: $($_.Exception.Message)" 'ERROR' }

    # ── NETWORK ──────────────────────────────────────────────────
    try {
        $nics = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface -eq $true -and $_.Virtual -eq $false })
        if ($nics.Count -gt 0) {
            Write-SysInfoHeader 'NETWORK'
            foreach ($n in $nics) {
                $ip = @(Get-NetIPAddress -InterfaceIndex $n.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress }) -join ', '
                Write-SysInfoLine '►' $n.Name "$($n.InterfaceDescription.Trim())  [$(if ($n.LinkSpeed) { $n.LinkSpeed } else { 'N/A' })]" Cyan
                Write-SysInfoLine '▪' '  IPv4' $(if ($ip) { $ip } else { 'N/A' }) Gray
            }
        }
    } catch { Write-Log "SysInfo Network: $($_.Exception.Message)" 'WARN' }

    Write-BoxEmpty
    Write-BoxBot
}

# ════════════════════════════════════════════════════════════════
#  HEALTH DIAGNOSTICS  (single source: $Script:Health -> console / HTML / JSON)
# ════════════════════════════════════════════════════════════════

function Add-HealthCheck {
    # Displays the line, feeds $Script:Health AND the Health result (never two diverging sources).
    param([string]$Op, [string]$Label, [string]$Val, [ValidateSet('GOOD', 'MEDIUM', 'CRITICAL', 'UNKNOWN', 'INFO')][string]$St, [string]$Det = '')
    $bg = switch ($St) { 'GOOD' { 'DarkGreen' } 'MEDIUM' { 'DarkYellow' } 'CRITICAL' { 'DarkRed' } 'UNKNOWN' { 'DarkMagenta' } default { 'DarkGray' } }
    $fc = switch ($St) { 'GOOD' { 'Green' } 'MEDIUM' { 'Yellow' } 'CRITICAL' { 'Red' } 'UNKNOWN' { 'Magenta' } default { 'Gray' } }
    $tag = switch ($St) { 'GOOD' { '  GOOD ' } 'MEDIUM' { 'MEDIUM ' } 'CRITICAL' { 'CRIT.  ' } 'UNKNOWN' { 'UNKNOWN' } default { '  ---  ' } }
    $lp = (Format-Fit $Label 30).PadRight(32, '.')
    wc "    $lp " DarkGray -n
    wh " $tag " -ForegroundColor White -BackgroundColor $bg -NoNewline
    wh "  $(Format-Fit $Val 54)" -ForegroundColor $fc
    if ($Det) { wc "           >> $Det" DarkGray }
    if ($St -ne 'INFO') {
        Add-Health $Label $Val $St $Det
        Add-Result $Op (ConvertTo-ResultStatus $St) "$Val$(if ($Det) { " | $Det" })" 'Health'
    } else {
        Write-Log "INFO (not scored) $Label : $Val $Det" 'INFO'
    }
}

function Write-HealthDiag {
    Write-Section 'HEALTH DIAGNOSTICS' '+'
    Write-Log 'Starting health diagnostics' 'INFO'
    $cpuName = ''

    # ── CPU ──
    wc ''; wc "    -- CPU $('-' * 68)" DarkGray
    try {
        $cpu = @(Get-CachedCim 'Win32_Processor')[0]
        $cpuName = "$($cpu.Name)".Trim()
        if ($null -eq $cpu.LoadPercentage) {
            Add-HealthCheck 'Health_CPU' 'CPU Load' 'not reported' 'UNKNOWN' 'LoadPercentage is empty'
        } else {
            $load = [int]$cpu.LoadPercentage
            $stLoad = if ($load -gt 90) { 'CRITICAL' } elseif ($load -gt 75) { 'MEDIUM' } else { 'GOOD' }
            Add-HealthCheck 'Health_CPU' 'CPU Load' "$load%  [$(New-Bar $load 16)]" $stLoad
        }
        $freqMax = [int]$cpu.MaxClockSpeed
        $freqCur = Get-CpuFrequencyMhz
        if ($freqCur -gt 0 -and $freqMax -gt 0) {
            $pf = [math]::Round($freqCur / $freqMax * 100)
            $stF = if ($pf -lt 40) { 'MEDIUM' } else { 'GOOD' }
            Add-HealthCheck 'Health_CPU_Freq' 'CPU Frequency' "$([math]::Round($freqCur / 1000, 2)) GHz / $([math]::Round($freqMax / 1000, 2)) GHz base ($pf%)" $stF $(if ($pf -lt 40) { 'Possible throttling / power saving' } else { '' })
        } else {
            Add-HealthCheck 'Health_CPU_Freq' 'CPU Frequency' "base $([math]::Round($freqMax / 1000, 2)) GHz (live frequency not available)" 'INFO'
        }
    } catch { Add-HealthCheck 'Health_CPU' 'CPU' 'Unable to read' 'UNKNOWN' $_.Exception.Message }

    # ── Thermal zones (ACPI - not necessarily the CPU) ──
    try {
        $temps = @(Get-CimInstance -Namespace root/WMI -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop)
        $i = 1
        foreach ($t in $temps) {
            $c = [math]::Round($t.CurrentTemperature / 10 - 273.15, 1)
            if ($c -lt 0 -or $c -gt 150) { Add-HealthCheck "Health_Temp_$i" "ACPI thermal zone $i" "implausible value ($c C)" 'INFO'; $i++; continue }
            $stT = if ($c -gt 90) { 'CRITICAL' } elseif ($c -gt 75) { 'MEDIUM' } else { 'GOOD' }
            Add-HealthCheck "Health_Temp_$i" "ACPI thermal zone $i" "$c C  [$(New-Bar ([int][math]::Min($c, 100)) 14)]" $stT 'ACPI zone: not guaranteed to be the CPU die'
            $i++
        }
        if ($temps.Count -eq 0) { Add-HealthCheck 'Health_Temp' 'Temperature' 'no ACPI thermal zone exposed' 'INFO' }
    } catch { Add-HealthCheck 'Health_Temp' 'Temperature' 'sensor not available (not scored)' 'INFO' }

    # ── RAM / page file ──
    wc ''; wc "    -- MEMORY $('-' * 65)" DarkGray
    try {
        $os = @(Get-CachedCim 'Win32_OperatingSystem')[0]
        $tot = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1); $free = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
        $pct = if ($tot -gt 0) { [math]::Round(($tot - $free) / $tot * 100, 1) } else { 0 }
        $st = if ($pct -gt 90) { 'CRITICAL' } elseif ($pct -gt 75) { 'MEDIUM' } else { 'GOOD' }
        Add-HealthCheck 'Health_RAM' 'RAM Usage' "$pct% ($([math]::Round($tot - $free, 1))/$tot GB)  [$(New-Bar ([int]$pct) 16)]" $st "Free: $free GB"
    } catch { Add-HealthCheck 'Health_RAM' 'RAM Usage' 'Unable to read' 'UNKNOWN' $_.Exception.Message }
    try {
        $pf = @(Get-CachedCim 'Win32_PageFileUsage')
        $alloc = ($pf | Measure-Object -Property AllocatedBaseSize -Sum).Sum
        $cur = ($pf | Measure-Object -Property CurrentUsage -Sum).Sum
        if ($pf.Count -gt 0 -and $alloc -gt 0) {
            $pp = [math]::Round($cur / $alloc * 100, 1)
            $st = if ($pp -gt 90) { 'CRITICAL' } elseif ($pp -gt 70) { 'MEDIUM' } else { 'GOOD' }
            Add-HealthCheck 'Health_Pagefile' 'Page file usage' "$pp% ($cur/$alloc MB)" $st
        } else { Add-HealthCheck 'Health_Pagefile' 'Page file' 'none reported (not scored)' 'INFO' }
    } catch { Add-HealthCheck 'Health_Pagefile' 'Page file' 'Unable to read' 'UNKNOWN' $_.Exception.Message }

    # ── Storage ──
    wc ''; wc "    -- STORAGE $('-' * 64)" DarkGray
    try {
        foreach ($v in @(Get-VolumeInventory | Where-Object { $_.DriveType -eq 'Fixed' })) {
            $pf = if ($v.Size -gt 0) { [math]::Round($v.SizeRemaining / $v.Size * 100, 1) } else { 0 }
            $st = if ($pf -lt 10) { 'CRITICAL' } elseif ($pf -lt 20) { 'MEDIUM' } else { 'GOOD' }
            $lbl = if ($v.Label) { $v.Label } else { 'Volume' }
            Add-HealthCheck "Disk $($v.DriveLetter): - Space ($lbl)" "Disk $($v.DriveLetter): $lbl" "$pf% free ($([math]::Round($v.SizeRemaining / 1GB, 1)) GB / $([math]::Round($v.Size / 1GB, 1)) GB)" $st
        }
    } catch { Add-HealthCheck 'Health_Disks' 'Disk space' 'Unable to read' 'UNKNOWN' $_.Exception.Message }
    try {
        $i = 0
        foreach ($pd in @(Get-PhysicalDisk -ErrorAction Stop)) {
            $h = "$($pd.HealthStatus)"
            $st = switch ($h) { 'Healthy' { 'GOOD' } 'Warning' { 'MEDIUM' } 'Unhealthy' { 'CRITICAL' } default { 'UNKNOWN' } }
            Add-HealthCheck "Health_SMART_$($pd.DeviceId)" "Storage health: $("$($pd.FriendlyName)".Trim())" $(if ($h) { $h } else { 'not reported' }) $st 'Windows storage health status (not a full SMART analysis)'
            $i++
        }
        if ($i -eq 0) { Add-HealthCheck 'Health_SMART' 'Storage health' 'no physical disk returned' 'UNKNOWN' }
    } catch { Add-HealthCheck 'Health_SMART' 'Storage health' 'Unable to read' 'UNKNOWN' $_.Exception.Message }

    # ── GPU ──
    wc ''; wc "    -- GPU $('-' * 69)" DarkGray
    try {
        foreach ($g in @(Get-GpuList)) {
            $bad = ($g.ErrorCode -ne 0) -or ($g.Status -and $g.Status -ne 'OK')
            Add-HealthCheck "Health_GPU_$($g.Name -replace '[^\w]', '_')" "GPU: $($g.Name)" "$($g.Kind) | $($g.Vram) $($g.Resolution)".Trim() $(if ($bad) { 'MEDIUM' } else { 'GOOD' }) $(if ($bad) { "Device status '$($g.Status)', error code $($g.ErrorCode)" } else { '' })
        }
    } catch { Add-HealthCheck 'Health_GPU' 'GPU' 'Unable to read' 'UNKNOWN' $_.Exception.Message }

    # ── Network ──
    wc ''; wc "    -- NETWORK $('-' * 65)" DarkGray
    try {
        $nics = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface -eq $true -and $_.Virtual -eq $false })
        if ($nics.Count -eq 0) { Add-HealthCheck 'Health_Net' 'Network' 'no physical adapter is up (not scored)' 'INFO' }
        foreach ($n in $nics) {
            $ip = @(Get-NetIPAddress -InterfaceIndex $n.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress }) -join ', '
            Add-HealthCheck "Health_Net_$($n.Name -replace '[^\w]', '_')" "Net: $($n.Name)" "$(if ($ip) { $ip } else { 'no IPv4' })  $($n.LinkSpeed)".Trim() $(if ($ip) { 'GOOD' } else { 'MEDIUM' })
        }
        $gw = Get-DefaultGateway
        if ($gw) {
            $pg = Test-GatewayPing $gw
            if ($pg.Ok) {
                $st = if ($pg.Ms -gt 100) { 'MEDIUM' } else { 'GOOD' }
                Add-HealthCheck 'Health_PingGW' 'Ping gateway' "$($pg.Ms) ms to $gw" $st
            } else {
                Add-HealthCheck 'Health_PingGW' 'Ping gateway' "no ICMP reply from $gw ($($pg.Status))" 'MEDIUM' 'Some routers filter ICMP'
            }
        } else { Add-HealthCheck 'Health_PingGW' 'Ping gateway' 'no default gateway (not scored)' 'INFO' }
    } catch { Add-HealthCheck 'Health_Net' 'Network' 'Unable to read' 'UNKNOWN' $_.Exception.Message }

    # ── System ──
    wc ''; wc "    -- SYSTEM $('-' * 66)" DarkGray
    try {
        $bat = @(Get-CachedCim 'Win32_Battery')
        if ($bat.Count -gt 0) {
            $b = $bat[0]; $lvl = [int]$b.EstimatedChargeRemaining
            $stMap = @{ 1 = 'On battery'; 2 = 'On AC'; 3 = 'Fully charged'; 4 = 'Low'; 5 = 'Critical'; 6 = 'Charging'; 7 = 'Charging (high)'; 8 = 'Charging (low)'; 9 = 'Charging (critical)'; 11 = 'Partially charged' }
            $txt = if ($stMap[[int]$b.BatteryStatus]) { $stMap[[int]$b.BatteryStatus] } else { 'Unknown' }
            $onBat = @(1, 4, 5) -contains [int]$b.BatteryStatus
            $st = if ($onBat -and $lvl -lt 10) { 'CRITICAL' } elseif ($onBat -and $lvl -lt 20) { 'MEDIUM' } else { 'GOOD' }
            Add-HealthCheck 'Health_Battery' 'Battery' "$lvl% $txt" $st
        } else { Add-HealthCheck 'Health_Battery' 'Battery' 'none detected (not scored)' 'INFO' }
    } catch { Add-HealthCheck 'Health_Battery' 'Battery' 'Unable to read' 'UNKNOWN' $_.Exception.Message }
    try {
        $os = @(Get-CachedCim 'Win32_OperatingSystem')[0]
        $up = (Get-Date) - $os.LastBootUpTime
        $st = if ($up.TotalDays -gt 30) { 'MEDIUM' } else { 'GOOD' }
        Add-HealthCheck 'Health_Uptime' 'Uptime' "$([int]$up.TotalDays)d $($up.Hours)h $($up.Minutes)m" $st $(if ($up.TotalDays -gt 30) { 'Restart recommended (Fast Startup keeps the kernel session across shutdowns)' } else { '' })
    } catch { Add-HealthCheck 'Health_Uptime' 'Uptime' 'Unable to read' 'UNKNOWN' $_.Exception.Message }
    try {
        $cnt = 0
        try {
            $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System', 'Application'; Level = 1, 2; StartTime = (Get-Date).AddHours(-1) } -MaxEvents 100 -ErrorAction Stop)
            $cnt = $ev.Count
        } catch {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
        }
        $st = if ($cnt -gt 20) { 'CRITICAL' } elseif ($cnt -gt 5) { 'MEDIUM' } else { 'GOOD' }
        Add-HealthCheck 'Health_EventLog' 'Error events (last hour)' "$cnt event(s)$(if ($cnt -ge 100) { ' (capped at 100)' })" $st
    } catch { Add-HealthCheck 'Health_EventLog' 'Error events (last hour)' 'Unable to read' 'UNKNOWN' $_.Exception.Message }

    # Component box (health items only; the overall score is computed at the end for all steps)
    $s = Get-SanteSummary $Script:Health @()
    wc ''
    Write-BoxTop
    Write-BoxTitle 'COMPONENT HEALTH' Cyan
    Write-BoxThin
    Write-BoxLine "  GOOD: $($s.Good)   MEDIUM: $($s.Medium)   CRITICAL: $($s.Critical)   UNKNOWN: $($s.Unknown)" $(if ($s.Critical -gt 0) { 'Red' } elseif ($s.Medium -gt 0 -or $s.Unknown -gt 0) { 'Yellow' } else { 'Green' })
    Write-BoxBot
}


# ════════════════════════════════════════════════════════════════
#  CLEANUP  (real before/after measurement; nothing outside the listed folders)
# ════════════════════════════════════════════════════════════════

function Remove-FolderContent {
    # Deletes files one by one and sums ONLY the bytes of files really deleted (locked files are not counted as freed).
    param([string]$Path, [int]$OlderThanDays = 0, [string[]]$Include)
    $r = [ordered]@{ Path = $Path; Exists = $false; Files = 0; Deleted = 0; Failed = 0; FreedBytes = [int64]0 }
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.Length -lt 10 -or $Path -match '^[A-Za-z]:\\?$') { throw "Refusing to clean unsafe path '$Path'" }
    if (-not (Test-Path -LiteralPath $Path)) { return [PSCustomObject]$r }
    $r.Exists = $true
    $gc = @{ LiteralPath = $Path; Recurse = $true; Force = $true; File = $true; ErrorAction = 'SilentlyContinue' }
    if ($Include) { $gc['Include'] = $Include }
    $files = @(Get-ChildItem @gc)
    if ($OlderThanDays -gt 0) { $cut = (Get-Date).AddDays(-$OlderThanDays); $files = @($files | Where-Object { $_.LastWriteTime -lt $cut }) }
    $r.Files = $files.Count
    foreach ($f in $files) {
        $len = [int64]$f.Length
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $r.Deleted++; $r.FreedBytes += $len } catch { $r.Failed++ }
    }
    if ($OlderThanDays -eq 0 -and -not $Include) {
        $dirs = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -Directory -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)
        foreach ($d in $dirs) {
            if (@(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) { Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue }
        }
    }
    return [PSCustomObject]$r
}

function Get-CleanupStepResult {
    param($R, [string]$Extra = '')
    $mb = [math]::Round($R.FreedBytes / 1MB, 1)
    $x = @{ Files = $R.Files; Deleted = $R.Deleted; Failed = $R.Failed; FreedMB = $mb }
    if (-not $R.Exists) { return (New-StepResult 'OK' 'Folder not present (nothing to clean)' $x) }
    if ($R.Files -eq 0) { return (New-StepResult 'OK' "Nothing to clean (0 MB)$Extra" $x) }
    if ($R.Failed -eq 0) { return (New-StepResult 'OK' "$mb MB really freed ($($R.Deleted) files)$Extra" $x) }
    if ($R.Deleted -gt 0) { return (New-StepResult 'OK' "$mb MB really freed ($($R.Deleted) files); $($R.Failed) in use, skipped$Extra" $x) }
    return (New-StepResult 'WARN' "Nothing could be deleted ($($R.Failed) files in use)$Extra" $x)
}

function Start-Cleanup {
    Write-Section 'SYSTEM CLEANUP' '*'
    Write-Log 'Starting cleanup' 'INFO'
    $sysRoot = $env:SystemRoot

    Invoke-Step 'TEMP_User' 'User temp files' 'Cleanup' { Get-CleanupStepResult (Remove-FolderContent -Path $env:TEMP) }
    Invoke-Step 'TEMP_Sys' 'System temp files' 'Cleanup' { Get-CleanupStepResult (Remove-FolderContent -Path (Join-Path $sysRoot 'Temp')) }
    Invoke-Step 'Prefetch' 'Prefetch (older than 30 days)' 'Cleanup' { Get-CleanupStepResult (Remove-FolderContent -Path (Join-Path $sysRoot 'Prefetch') -OlderThanDays 30 -Include '*.pf') }
    Invoke-Step 'WU_Cache' 'Windows Update download cache' 'Cleanup' {
        $svc = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
        $note = if ($svc -and $svc.Status -eq 'Running') { ' (Windows Update service running: some files may be in use)' } else { '' }
        Get-CleanupStepResult (Remove-FolderContent -Path (Join-Path $sysRoot 'SoftwareDistribution\Download')) $note
    }
    Invoke-Step 'Thumbnails' 'Thumbnail / icon caches' 'Cleanup' {
        $exp = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer'
        Get-CleanupStepResult (Remove-FolderContent -Path $exp -Include 'thumbcache_*.db', 'iconcache_*.db')
    }
    Invoke-Step 'INetCache' 'Internet cache' 'Cleanup' { Get-CleanupStepResult (Remove-FolderContent -Path (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\INetCache')) }
    Invoke-Step 'LogsCBS' 'Old CBS logs (> 30 days)' 'Cleanup' {
        # v7.3.2 deleted ALL CBS logs right before DISM/SFC: recent logs are now kept for diagnostics.
        Get-CleanupStepResult (Remove-FolderContent -Path (Join-Path $sysRoot 'Logs\CBS') -OlderThanDays 30 -Include '*.log', '*.cab')
    }
    Invoke-Step 'DNS' 'DNS cache' 'Cleanup' {
        try { Clear-DnsClientCache -ErrorAction Stop; New-StepResult 'OK' 'Flushed' }
        catch {
            $r = Invoke-NativeCapture (Get-SystemExe 'ipconfig.exe') '/flushdns' 30
            if ($r.Started -and $r.ExitCode -eq 0) { New-StepResult 'OK' 'Flushed (ipconfig)' } else { New-StepResult 'ERROR' "Flush failed (exit code $($r.ExitCode))" }
        }
    }
    Invoke-Step 'RecycleBin' 'Recycle Bin' 'Cleanup' {
        $shell = New-Object -ComObject Shell.Application
        $bin = $shell.Namespace(0xA)
        $before = @($bin.Items()).Count
        if ($before -eq 0) { return (New-StepResult 'OK' 'Already empty') }
        Clear-RecycleBin -Force -ErrorAction Stop
        $after = @($shell.Namespace(0xA).Items()).Count
        if ($after -eq 0) { New-StepResult 'OK' "Emptied ($before items)" } else { New-StepResult 'WARN' "$after of $before items remain" }
    }
}


# ════════════════════════════════════════════════════════════════
#  REPAIR  (DISM -> SFC -> BCD)   Priority: reliability of DISM results
# ════════════════════════════════════════════════════════════════

function Get-RepairPreflight {
    $pf = [ordered]@{ PendingReboot = @(); FreeGB = $null; TrustedInstaller = 'Unknown'; Busy = @(); BlockDism = $false; Warnings = @(); Info = @() }
    $pf.PendingReboot = @(Get-PendingRebootIndicators)
    if ($pf.PendingReboot.Count -gt 0) { $pf.Warnings += "Restart pending ($($pf.PendingReboot -join ', ')): DISM/SFC results may be unreliable" }
    try {
        $drv = ($env:SystemDrive).TrimEnd(':')
        $v = @(Get-Volume -DriveLetter $drv -ErrorAction Stop)[0]
        $pf.FreeGB = [math]::Round($v.SizeRemaining / 1GB, 1)
        if ($pf.FreeGB -lt 2) { $pf.Warnings += "Only $($pf.FreeGB) GB free on $env:SystemDrive: RestoreHealth may fail" }
    } catch { $pf.Warnings += "Free space not readable: $($_.Exception.Message)" }
    try {
        $ti = @(Get-CimInstance Win32_Service -Filter "Name='TrustedInstaller'" -ErrorAction Stop)
        if ($ti.Count -gt 0) {
            $pf.TrustedInstaller = "$($ti[0].StartMode)/$($ti[0].State)"
            if ($ti[0].StartMode -eq 'Disabled') { $pf.Warnings += 'TrustedInstaller service is Disabled: DISM/SFC cannot work' ; $pf.BlockDism = $true }
        }
    } catch { $pf.Warnings += "TrustedInstaller state not readable: $($_.Exception.Message)" }
    $busy = @(Get-Process -Name dism, DismHost -ErrorAction SilentlyContinue)
    if ($busy.Count -gt 0) { $pf.Busy = @($busy | ForEach-Object { $_.ProcessName }); $pf.BlockDism = $true; $pf.Warnings += 'Another DISM operation is already running' }
    # TiWorker is often active after a Windows Update: informational only (never lowers the overall status).
    if (@(Get-Process -Name TiWorker -ErrorAction SilentlyContinue).Count -gt 0) { $pf.Info += 'TiWorker active: operations may be slower' }
    return [PSCustomObject]$pf
}

function Get-PreflightResult {
    # Pure: warnings (restart pending, low space, TrustedInstaller disabled, DISM busy) -> WARN ; information only -> OK.
    param($Pf)
    if (@($Pf.Warnings).Count -gt 0) { return @{ St = 'WARN'; Msg = (@($Pf.Warnings) -join ' | ') } }
    $m = "No restart pending, $($Pf.FreeGB) GB free, TrustedInstaller $($Pf.TrustedInstaller)"
    if (@($Pf.Info).Count -gt 0) { $m += " ($(@($Pf.Info) -join '; '))" }
    return @{ St = 'OK'; Msg = $m }
}

function Invoke-DismRun {
    param([string]$Op, [string]$ArgText, [int]$TimeoutSec)
    $full = "$ArgText /LogPath:`"$($Script:DismLog)`""
    Write-Log "DISM $Op : dism.exe $full (timeout ${TimeoutSec}s)" 'INFO'
    $run = Invoke-NativeCapture (Get-SystemExe 'dism.exe') $full $TimeoutSec
    $lines = @($run.Text -split "`r`n" | Select-Object -First 40)
    Write-Log "DISM $Op : exit=$($run.ExitCode) started=$($run.Started) timedOut=$($run.TimedOut) $($run.Seconds)s`r`n$($lines -join "`r`n")" 'INFO'
    return $run
}

function Get-ImageHealthViaCmdlet {
    # Language-independent cross-check, used ONLY when the dism.exe text could not be interpreted. To confirm on machine.
    try {
        $r = Repair-WindowsImage -Online -CheckHealth -ErrorAction Stop
        return (ConvertTo-ImageHealthState $r.ImageHealthState)
    } catch { Write-Log "Repair-WindowsImage fallback failed: $($_.Exception.Message)" 'WARN'; return 'Unknown' }
}

function Add-DismHealthResult {
    param([string]$Name, [string]$Label, $Run, $V, [string]$Key)
    switch ($V.State) {
        'Healthy' { $st = 'OK'; $msg = 'No component store corruption detected' }
        'Repairable' { $st = 'WARN'; $msg = 'Corruption detected (repairable)' }
        'NonRepairable' { $st = 'ERROR'; $msg = 'Component store is NOT repairable' }
        'Failed' { $st = 'ERROR'; $msg = "Command failed: $($V.Reason)" }
        default { $st = 'UNKNOWN'; $msg = "Could not be determined: $($V.Reason)" }
    }
    $x = @{ State = $V.State; ExitCode = $V.ExitCode; Hresult = $V.Hresult; Seconds = $Run.Seconds; Reason = $V.Reason; NextAction = $V.Next; RebootRequired = $V.RebootRequired; TimedOut = $Run.TimedOut }
    $Script:DismInfo[$Key] = $x
    Write-Log "$Name : $st - $msg" $st
    Add-Result $Name $st $msg 'Repair' $x
    Write-StepLine $Label $msg $st
}

function Add-SkipRow {
    param([string]$Name, [string]$Label, [string]$Reason, [string]$Sec = 'Repair', [string]$Key = '')
    Write-Log "$Name : SKIP - $Reason" 'INFO'
    Add-Result $Name 'SKIP' $Reason $Sec @{ State = 'Skipped'; Reason = $Reason }
    Write-StepLine $Label $Reason 'SKIP'
    if ($Key) { $Script:DismInfo[$Key] = @{ State = 'Skipped'; Reason = $Reason } }
}

function Start-Repair {
    Write-Section 'SYSTEM REPAIR (DISM / SFC / BCD)' '#'
    Write-Log 'Starting repair' 'INFO'
    $Script:DismCorrupted = $false
    $Script:DismInfo = [ordered]@{ Final = 'NotRun' }

    $pf = Get-RepairPreflight
    $Script:DismInfo['Preflight'] = @{ PendingReboot = @($pf.PendingReboot); FreeGB = $pf.FreeGB; TrustedInstaller = $pf.TrustedInstaller; Busy = @($pf.Busy); Warnings = @($pf.Warnings); Info = @($pf.Info) }
    foreach ($w in $pf.Warnings) { Write-Log "Preflight: $w" 'WARN' }
    foreach ($i in $pf.Info) { Write-Log "Preflight: $i" 'INFO' }
    $pr = Get-PreflightResult $pf
    Add-Result 'Repair_Preflight' $pr.St $pr.Msg 'Repair' @{ Warnings = @($pf.Warnings); Info = @($pf.Info) }
    Write-StepLine 'Pre-checks' $pr.Msg $pr.St
    if ($pf.BlockDism) {
        $why = if ($pf.Busy.Count -gt 0) { 'another DISM operation is running' } else { 'TrustedInstaller is disabled' }
        Add-SkipRow 'DISM_Check' 'DISM CheckHealth' "Not run: $why" 'Repair' 'Check'
        Add-SkipRow 'DISM_Scan' 'DISM ScanHealth' "Not run: $why" 'Repair' 'Scan'
        Add-SkipRow 'DISM_Restore' 'DISM RestoreHealth' "Not run: $why" 'Repair' 'Restore'
        Add-SkipRow 'SFC' 'SFC /scannow' "Not run: $why" 'Repair'
        $Script:DismInfo.Final = 'NotRun'
        Start-BcdCheck
        return
    }

    # ── 1. CheckHealth ──
    $dismRunning = $false
    Write-Info 'DISM CheckHealth (fast)...'
    $chk = Invoke-DismRun 'CheckHealth' '/Online /Cleanup-Image /CheckHealth' 900
    $vc = Get-DismHealthVerdict $chk.ExitCode $chk.Text $chk.Started $chk.TimedOut
    if ($vc.State -eq 'Unknown') {
        $alt = Get-ImageHealthViaCmdlet
        if ($alt -ne 'Unknown') { $vc.State = $alt; $vc.Reason = "Interpreted via Repair-WindowsImage ImageHealthState ($alt)" }
    }
    Add-DismHealthResult 'DISM_Check' 'DISM CheckHealth' $chk $vc 'Check'
    if ($chk.TimedOut) { $dismRunning = $true }

    $needRestore = $false
    $scanV = $null
    if ($dismRunning) {
        Add-SkipRow 'DISM_Scan' 'DISM ScanHealth' 'Not run: previous DISM still running (timeout, not killed)' 'Repair' 'Scan'
    } elseif ($vc.State -in @('Repairable', 'NonRepairable')) {
        $Script:DismCorrupted = $true; $needRestore = $true
        Add-SkipRow 'DISM_Scan' 'DISM ScanHealth' 'Not needed: CheckHealth already reported corruption' 'Repair' 'Scan'
    } else {
        # Healthy, Failed or Unknown -> never trust: run ScanHealth
        Write-Info 'DISM ScanHealth (several minutes)...'
        $scan = Invoke-DismRun 'ScanHealth' '/Online /Cleanup-Image /ScanHealth' 3600
        $scanV = Get-DismHealthVerdict $scan.ExitCode $scan.Text $scan.Started $scan.TimedOut
        Add-DismHealthResult 'DISM_Scan' 'DISM ScanHealth' $scan $scanV 'Scan'
        if ($scan.TimedOut) { $dismRunning = $true }
        if ($scanV.State -in @('Repairable', 'NonRepairable')) { $Script:DismCorrupted = $true; $needRestore = $true }
    }

    # ── 2. RestoreHealth (+ verification) ──
    if ($dismRunning) {
        Add-SkipRow 'DISM_Restore' 'DISM RestoreHealth' 'Not run: DISM still running' 'Repair' 'Restore'
        $Script:DismInfo.Final = 'Failed'
    } elseif (-not $needRestore) {
        $healthy = ($vc.State -eq 'Healthy') -or ($null -ne $scanV -and $scanV.State -eq 'Healthy')
        if ($null -ne $scanV -and $scanV.State -eq 'Healthy') {
            Add-SkipRow 'DISM_Restore' 'DISM RestoreHealth' 'Not needed: ScanHealth found no corruption' 'Repair' 'Restore'
            $Script:DismInfo.Final = 'Healthy'
        } elseif ($healthy -and $null -eq $scanV) {
            Add-SkipRow 'DISM_Restore' 'DISM RestoreHealth' 'Not needed: no corruption detected' 'Repair' 'Restore'
            $Script:DismInfo.Final = 'Healthy'
        } else {
            Add-SkipRow 'DISM_Restore' 'DISM RestoreHealth' 'Not run: corruption could not be confirmed (see CheckHealth/ScanHealth rows)' 'Repair' 'Restore'
            $Script:DismInfo.Final = $(if ($scanV -and $scanV.State -eq 'Failed' -or $vc.State -eq 'Failed') { 'Failed' } else { 'Unknown' })
        }
    } else {
        Write-Info 'DISM RestoreHealth: can take a long time and may appear stuck at 20% or 62.3% - this is normal.'
        $rr = Invoke-DismRun 'RestoreHealth' '/Online /Cleanup-Image /RestoreHealth' 5400
        $vr = Get-DismOperationVerdict $rr.ExitCode $rr.Text $rr.Started $rr.TimedOut
        if ($rr.TimedOut) { $dismRunning = $true }
        $x = @{ State = $vr.State; ExitCode = $vr.ExitCode; Hresult = $vr.Hresult; Seconds = $rr.Seconds; Reason = $vr.Reason; NextAction = $vr.Next; RebootRequired = $vr.RebootRequired; TimedOut = $rr.TimedOut }
        if ($vr.State -eq 'Succeeded') {
            Write-Info 'Verifying with CheckHealth...'
            $ver = Invoke-DismRun 'CheckHealth(verify)' '/Online /Cleanup-Image /CheckHealth' 900
            $vv = Get-DismHealthVerdict $ver.ExitCode $ver.Text $ver.Started $ver.TimedOut
            if ($vv.State -eq 'Healthy') { $st = 'OK'; $msg = 'RestoreHealth completed and verified healthy'; $Script:DismInfo.Final = 'Repaired' }
            elseif ($vv.State -in @('Repairable', 'NonRepairable')) { $st = 'ERROR'; $msg = 'RestoreHealth completed but CheckHealth STILL reports corruption'; $Script:DismInfo.Final = 'StillCorrupt' }
            else { $st = 'WARN'; $msg = "RestoreHealth completed, verification inconclusive ($($vv.State))"; $Script:DismInfo.Final = 'Unknown' }
            if ($vr.RebootRequired) { $msg += ' - restart required'; if ($st -eq 'OK') { $st = 'WARN' } }
            $x['Verification'] = $vv.State
            Add-Result 'DISM_Restore' $st $msg 'Repair' $x; Write-Log "DISM_Restore : $st - $msg" $st; Write-StepLine 'DISM RestoreHealth' $msg $st
            $Script:DismInfo['Restore'] = $x
            Add-DismHealthResult 'DISM_Verify' 'DISM verification' $ver $vv 'Verify'
        } elseif ($vr.State -eq 'Failed') {
            $msg = "RestoreHealth failed: $($vr.Reason)"; if ($vr.Next) { $msg += " Next: $($vr.Next)" }
            Add-Result 'DISM_Restore' 'ERROR' $msg 'Repair' $x; Write-Log "DISM_Restore : ERROR - $msg" 'ERROR'; Write-StepLine 'DISM RestoreHealth' $msg 'ERROR'
            $Script:DismInfo['Restore'] = $x; $Script:DismInfo.Final = 'Failed'
        } else {
            $msg = "RestoreHealth result could not be determined: $($vr.Reason)"
            Add-Result 'DISM_Restore' 'UNKNOWN' $msg 'Repair' $x; Write-Log "DISM_Restore : UNKNOWN - $msg" 'WARN'; Write-StepLine 'DISM RestoreHealth' $msg 'UNKNOWN'
            $Script:DismInfo['Restore'] = $x; $Script:DismInfo.Final = 'Unknown'
        }
    }

    # ── 3. SFC (always after DISM) ──
    if ($dismRunning) {
        Add-SkipRow 'SFC' 'SFC /scannow' 'Not run: DISM still running' 'Repair'
    } else {
        Write-Info 'SFC /scannow (5 to 30 minutes)...'
        $sfc = Invoke-NativeCapture (Get-SystemExe 'sfc.exe') '/scannow' 3600
        Write-Log "SFC exit=$($sfc.ExitCode) timedOut=$($sfc.TimedOut) $($sfc.Seconds)s`r`n$($sfc.Text)" 'INFO'
        $sv = Get-SfcVerdict $sfc.ExitCode $sfc.Text $sfc.Started $sfc.TimedOut
        switch ($sv.State) {
            'Healthy' { $st = 'OK'; $msg = 'No integrity violations' }
            'Repaired' { $st = 'WARN'; $msg = 'Corrupt files repaired (re-run SFC to confirm; see CBS.log)' }
            'NotRepairable' { $st = 'ERROR'; $msg = $sv.Reason }
            'CouldNotRun' { $st = 'ERROR'; $msg = $sv.Reason }
            'PendingReboot' { $st = 'UNKNOWN'; $msg = $sv.Reason }
            'Failed' { $st = 'ERROR'; $msg = "Command failed: $($sv.Reason)" }
            default { $st = 'UNKNOWN'; $msg = "Could not be determined: $($sv.Reason)" }
        }
        $Script:SfcInfo = @{ State = $sv.State; ExitCode = $sv.ExitCode; Seconds = $sfc.Seconds; Reason = $sv.Reason; TimedOut = $sfc.TimedOut }
        Add-Result 'SFC' $st $msg 'Repair' $Script:SfcInfo
        Write-Log "SFC : $st - $msg" $st
        Write-StepLine 'SFC /scannow' $msg $st
    }

    Start-BcdCheck
}

function Start-BcdCheck {
    Invoke-Step 'BCD' 'BCD store readable' 'Repair' {
        $r = Invoke-NativeCapture (Get-SystemExe 'bcdedit.exe') '/enum' 60
        if (-not $r.Started) { return (New-StepResult 'ERROR' "bcdedit could not be started: $($r.Error)") }
        if ($r.ExitCode -ne 0) { return (New-StepResult 'ERROR' "bcdedit /enum failed (exit code $($r.ExitCode))") }
        $hasMgr = $r.Text -match '\{bootmgr\}'
        $hasCur = $r.Text -match '\{current\}|\{default\}'
        $hasWin = $r.Text -match '(?im)^\s*path\s+\S*winload\.(efi|exe)'
        $x = @{ BootMgr = $hasMgr; CurrentLoader = $hasCur; WinloadPath = $hasWin }
        if ($hasMgr -and $hasCur -and $hasWin) { return (New-StepResult 'OK' 'Store readable; {bootmgr} + current loader (winload) present. Does not prove bootability.' $x) }
        if (-not $hasMgr -and -not $hasCur) { return (New-StepResult 'UNKNOWN' 'Store readable but expected entries not recognized' $x) }
        return (New-StepResult 'WARN' 'Store readable but an expected entry is missing (bootmgr/current/winload)' $x)
    }
}

# ════════════════════════════════════════════════════════════════
#  DISK OPTIMIZATION  (identify first, then choose the right operation - or none)
# ════════════════════════════════════════════════════════════════

function Start-VolumeOptimization {
    param($Vol)
    $l = $Vol.DriveLetter; $plan = $Vol.Plan; $c = $Vol.Class
    $ct = if ($c) { "$($c.Type)/$($c.Confidence)" } else { 'unclassified' }
    $op = "Disk $l - Optimization ($($plan.Action))"
    $x = @{ Drive = $l; DiskNumber = $Vol.DiskNumber; Type = $(if ($c) { $c.Type } else { 'Unknown' }); Confidence = $(if ($c) { $c.Confidence } else { 'Low' }); Action = $plan.Action; Reason = $plan.Reason; Seconds = 0 }
    if ($plan.Action -eq 'Skip') {
        $st = if ($plan.Level -eq 'WARN') { 'WARN' } else { 'SKIP' }
        $msg = "Skipped [$ct]: $($plan.Reason)"
        Write-Log "$op : $st - $msg" 'INFO'
        Add-Result "Disk $l - Optimization (Skip)" $st $msg 'Optimization' $x
        Write-StepLine "Disk $l optimization" $msg $st
        return
    }
    if ($plan.Action -eq 'Defrag') { Write-Info "Disk ${l}: defragmentation of a hard disk can take a long time..." }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        if ($plan.Action -eq 'ReTrim') { Optimize-Volume -DriveLetter $l -ReTrim -ErrorAction Stop -Verbose:$false | Out-Null }
        else { Optimize-Volume -DriveLetter $l -Defrag -ErrorAction Stop -Verbose:$false | Out-Null }
        $sw.Stop(); $x.Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        $msg = "$($plan.Action) completed in $(Format-Duration $sw.Elapsed) [$ct]"
        Write-Log "$op : OK - $msg" 'OK'
        Add-Result $op 'OK' $msg 'Optimization' $x
        Write-StepLine "Disk $l optimization" $msg 'OK'
    } catch {
        $sw.Stop(); $x.Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        $msg = "$($plan.Action) FAILED: $($_.Exception.Message)"
        Write-Log "$op : ERROR - $msg" 'ERROR'
        Add-Result $op 'ERROR' $msg 'Optimization' $x
        Write-StepLine "Disk $l optimization" $msg 'ERROR'
    }
}

function Start-ComponentStoreCleanup {
    # v7.3.3 ran /AnalyzeComponentStore first: measured 444 s on the real run (58% of the whole run) to decide a step that
    # then took 1 s. It is no longer run automatically; the cleanup result relies on exit code + DISM success message.
    if ($Script:DismInfo.Contains('Final') -and $Script:DismInfo.Final -in @('StillCorrupt', 'Failed')) {
        Add-SkipRow 'WinSxS' 'Component store cleanup' "Not run: DISM repair state is '$($Script:DismInfo.Final)'" 'ComponentStore'
        return
    }
    if (@(Get-Process -Name dism, DismHost -ErrorAction SilentlyContinue).Count -gt 0) {
        Add-SkipRow 'WinSxS' 'Component store cleanup' 'Not run: another DISM operation is running' 'ComponentStore'
        return
    }
    Write-Info 'StartComponentCleanup (/ResetBase is never used)...'
    $cl = Invoke-DismRun 'StartComponentCleanup' '/Online /Cleanup-Image /StartComponentCleanup' 3600
    $v = Get-DismOperationVerdict $cl.ExitCode $cl.Text $cl.Started $cl.TimedOut
    $x = @{ State = $v.State; ExitCode = $v.ExitCode; Hresult = $v.Hresult; Seconds = $cl.Seconds; Reason = $v.Reason; RebootRequired = $v.RebootRequired; EffectVerified = $false }
    $Script:DismInfo['ComponentCleanup'] = $x
    switch ($v.State) {
        'Succeeded' { if ($v.RebootRequired) { $st = 'WARN'; $msg = 'Cleanup completed - restart required' } else { $st = 'OK'; $msg = "DISM reported success in $(Format-Duration ([timespan]::FromSeconds($cl.Seconds))) (effect not measured; see /AnalyzeComponentStore)" } }
        'Failed' { $st = 'ERROR'; $msg = "Cleanup failed: $($v.Reason)" }
        default { $st = 'UNKNOWN'; $msg = "Cleanup result could not be determined: $($v.Reason)" }
    }
    Add-Result 'WinSxS' $st $msg 'ComponentStore' $x
    Write-Log "WinSxS : $st - $msg" $st
    Write-StepLine 'Component store cleanup' $msg $st
}

function Start-Optimization {
    Write-Section 'DISK OPTIMIZATION' '~'
    Write-Log 'Starting optimization' 'INFO'
    $vols = @(Get-VolumeInventory)
    if ($vols.Count -eq 0) {
        Add-Result 'Optimization' 'UNKNOWN' 'No volume could be enumerated' 'Optimization'
        Write-StepLine 'Volumes' 'No volume could be enumerated' 'UNKNOWN'
    }
    try {
        $t = Get-ScheduledTask -TaskPath '\Microsoft\Windows\Defrag\' -TaskName 'ScheduledDefrag' -ErrorAction Stop
        $Script:Notes.Add("Windows ScheduledDefrag task state: $($t.State) (information only)")
        Write-Info "Windows 'ScheduledDefrag' task: $($t.State) (information only)"
    } catch { Write-Log "ScheduledDefrag task not readable: $($_.Exception.Message)" 'INFO' }
    if ($null -ne $Script:GlobalTrim -and $Script:GlobalTrim.Parsed) { Write-Log "Global TRIM: NTFS DisableDeleteNotify=$($Script:GlobalTrim.Ntfs)" 'INFO' }
    foreach ($v in $vols) { Start-VolumeOptimization $v }
    wc ''; wc "    -- COMPONENT STORE $('-' * 59)" DarkGray
    Start-ComponentStoreCleanup
}


# ── HTML assets (CSS / logo kept verbatim from v7.3.2) ──
$Script:HtmlCss = @'
*{box-sizing:border-box;margin:0;padding:0}
:root{
  --bg:       #080b12;
  --bg2:      #0d1117;
  --bg3:      #111827;
  --bg4:      #1a2235;
  --bg5:      #0a0f1a;
  --border:   #1e2d45;
  --border2:  #243350;
  --accent:   #00d4ff;
  --accent2:  #0099cc;
  --accent3:  #005f80;
  --purple:   #7c6af7;
  --green:    #00c896;
  --green2:   #00a678;
  --yellow:   #ffb347;
  --yellow2:  #cc8800;
  --red:      #ff4d6d;
  --red2:     #cc2244;
  --text:     #e2e8f0;
  --text2:    #94a3b8;
  --text3:    #475569;
  --ok-bg:    #002a1f;
  --warn-bg:  #2a1a00;
  --err-bg:   #2a0012;
  --skip-bg:  #141a24;
}

body{background:var(--bg);color:var(--text);font-family:'Segoe UI',system-ui,sans-serif;font-size:13px;line-height:1.6;min-height:100vh}

/* ══ HEADER ══════════════════════════════════════════════════════ */
header{
  background:linear-gradient(160deg,#060c1a 0%,#0a1628 50%,#060a14 100%);
  border-bottom:2px solid var(--accent3);
  padding:32px 48px 24px;
  position:relative;overflow:hidden
}
header::before{
  content:'';position:absolute;top:0;left:0;right:0;bottom:0;
  background:radial-gradient(ellipse at 20% 50%,rgba(0,212,255,.06) 0%,transparent 60%),
             radial-gradient(ellipse at 80% 20%,rgba(124,106,247,.05) 0%,transparent 50%);
  pointer-events:none
}
.logo{
  font-family:'Cascadia Code','Consolas','Courier New',monospace;
  font-size:10.5px;color:var(--accent);line-height:1.25;
  white-space:pre;margin:0 0 10px 0;
  text-shadow:0 0 20px rgba(0,212,255,.4)
}
.logo-sub{
  font-family:'Cascadia Code','Consolas',monospace;
  font-size:12px;color:var(--text2);letter-spacing:2px;
  margin-bottom:14px
}
.logo-sub b{color:var(--accent)}
.meta-bar{
  display:flex;flex-wrap:wrap;gap:8px 24px;
  font-size:11.5px;color:var(--text3);
  border-top:1px solid var(--border);padding-top:12px;margin-top:4px
}
.meta-bar span{display:flex;align-items:center;gap:6px}
.meta-bar b{color:var(--text2)}
.meta-dot{width:5px;height:5px;border-radius:50%;background:var(--accent);display:inline-block;box-shadow:0 0 6px var(--accent)}

/* ══ SCORE BANNER ════════════════════════════════════════════════ */
.score-bar{
  display:flex;align-items:center;gap:16px;
  padding:12px 48px;font-size:11px;font-weight:600;
  letter-spacing:1.5px;text-transform:uppercase;
  border-bottom:1px solid var(--border)
}
.score-ok   {background:linear-gradient(90deg,#001f14,var(--bg2));border-left:3px solid var(--green)}
.score-warn {background:linear-gradient(90deg,#1f1200,var(--bg2));border-left:3px solid var(--yellow)}
.score-err  {background:linear-gradient(90deg,#1f000a,var(--bg2));border-left:3px solid var(--red)}
.score-label{color:var(--text3)}
.score-pill{
  padding:3px 14px;border-radius:20px;font-size:11px;font-weight:700;
  letter-spacing:1px
}
.score-pill.ok  {background:var(--ok-bg); color:var(--green);border:1px solid var(--green2)}
.score-pill.warn{background:var(--warn-bg);color:var(--yellow);border:1px solid var(--yellow2)}
.score-pill.err {background:var(--err-bg); color:var(--red);  border:1px solid var(--red2)}
.score-counts{margin-left:auto;color:var(--text3);font-weight:400;font-size:11px;letter-spacing:.5px}
.score-counts b{color:var(--text2)}

/* ══ STAT CARDS ══════════════════════════════════════════════════ */
.cards{
  display:flex;flex-wrap:wrap;gap:12px;
  padding:20px 48px;background:var(--bg2);
  border-bottom:1px solid var(--border)
}
.card{
  background:var(--bg3);border:1px solid var(--border);
  border-radius:10px;padding:14px 20px;min-width:110px;
  text-align:center;transition:all .2s;cursor:default;position:relative;overflow:hidden
}
.card::after{
  content:'';position:absolute;top:0;left:0;right:0;height:2px;
  background:currentColor;opacity:.4;border-radius:10px 10px 0 0
}
.card:hover{border-color:var(--accent2);transform:translateY(-2px);box-shadow:0 4px 20px rgba(0,212,255,.1)}
.card .v{font-size:30px;font-weight:800;line-height:1;letter-spacing:-1px}
.card .l{font-size:9px;color:var(--text3);margin-top:6px;text-transform:uppercase;letter-spacing:2px}
.c-blue{color:var(--accent)}
.c-ok  {color:var(--green)}
.c-warn{color:var(--yellow)}
.c-err {color:var(--red)}
.c-skip{color:var(--text3)}
.c-pur {color:var(--purple)}

/* ══ LAYOUT ══════════════════════════════════════════════════════ */
main{padding:28px 48px;display:flex;flex-direction:column;gap:28px}
.row2{display:grid;grid-template-columns:1fr 1fr;gap:24px}
@media(max-width:960px){.row2{grid-template-columns:1fr}}

/* ══ PANELS ══════════════════════════════════════════════════════ */
.panel{
  background:var(--bg2);border:1px solid var(--border);
  border-radius:12px;overflow:hidden;
  box-shadow:0 2px 16px rgba(0,0,0,.3)
}
.panel-hdr{
  display:flex;align-items:center;gap:10px;
  padding:12px 18px;
  background:linear-gradient(90deg,var(--bg4) 0%,var(--bg2) 100%);
  border-bottom:1px solid var(--border)
}
.panel-hdr-icon{
  width:28px;height:28px;border-radius:6px;
  display:flex;align-items:center;justify-content:center;
  font-size:14px;flex-shrink:0
}
.panel-hdr-icon.blue{background:rgba(0,212,255,.12);color:var(--accent)}
.panel-hdr-icon.green{background:rgba(0,200,150,.12);color:var(--green)}
.panel-hdr-icon.purple{background:rgba(124,106,247,.12);color:var(--purple)}
.panel-title{font-size:11px;text-transform:uppercase;letter-spacing:2px;color:var(--text2);font-weight:600}
.panel-count{margin-left:auto;font-size:10px;color:var(--text3);background:var(--bg5);padding:2px 8px;border-radius:10px;border:1px solid var(--border)}

/* ══ SYSINFO TABLE ═══════════════════════════════════════════════ */
.si-table{width:100%;border-collapse:collapse}
.si-table tr{transition:background .15s}
.si-table tr:hover{background:rgba(0,212,255,.03)}
.si-key{
  padding:8px 16px;color:var(--text3);font-size:11px;
  width:32%;border-bottom:1px solid var(--border);
  white-space:nowrap;font-weight:500;letter-spacing:.3px
}
.si-val{
  padding:8px 16px;color:var(--text);font-size:12px;
  border-bottom:1px solid var(--border);
  font-family:'Cascadia Code','Consolas',monospace;
  word-break:break-word
}

/* ══ HEALTH TABLE ════════════════════════════════════════════════ */
.health-table{width:100%;border-collapse:collapse}
.health-table tr{transition:background .15s}
.health-table tr:hover td{background:rgba(0,212,255,.025)}
.health-table td{padding:8px 14px;font-size:12px;border-bottom:1px solid var(--border);vertical-align:middle}
.health-table .h-comp{color:var(--text2);font-size:11px;font-weight:500;white-space:nowrap}
.health-table .h-val {color:var(--text);font-family:'Cascadia Code','Consolas',monospace}
.health-table .h-det {color:var(--text3);font-size:11px}

/* ══ OPS TABLE ═══════════════════════════════════════════════════ */
.ops-table{width:100%;border-collapse:collapse}
.ops-table th{
  padding:10px 14px;text-align:left;font-size:9.5px;
  text-transform:uppercase;letter-spacing:1.5px;
  color:var(--accent2);background:var(--bg4);
  border-bottom:1px solid var(--border2);font-weight:600
}
.ops-table td{padding:8px 14px;font-size:12px;border-bottom:1px solid var(--border);vertical-align:middle}
.ops-table tr:hover td{background:rgba(255,255,255,.015)}
.ops-table .t-time{color:var(--text3);font-family:'Cascadia Code','Consolas',monospace;font-size:11px;white-space:nowrap}
.ops-table .t-op  {color:var(--text);font-weight:500}
.ops-table .t-det {color:var(--text2);font-size:11px}
.sec-row td{
  background:var(--bg5) !important;
  color:var(--accent2);font-size:9.5px;font-weight:700;
  text-transform:uppercase;letter-spacing:2.5px;
  padding:7px 14px;border-top:1px solid var(--border2)
}
.sec-row td::before{content:'// ';color:var(--accent3)}

/* ══ BADGES ══════════════════════════════════════════════════════ */
.bx{display:inline-flex;align-items:center;padding:3px 10px;border-radius:4px;font-size:10px;font-weight:700;letter-spacing:.8px;white-space:nowrap}
.bx-ok   {background:var(--ok-bg);  color:var(--green); border:1px solid var(--green2)}
.bx-warn {background:var(--warn-bg);color:var(--yellow);border:1px solid var(--yellow2)}
.bx-err  {background:var(--err-bg); color:var(--red);   border:1px solid var(--red2)}
.bx-skip {background:var(--skip-bg);color:var(--text3); border:1px solid var(--border)}
.bx-info {background:var(--bg4);    color:var(--accent);border:1px solid var(--accent3)}

/* ══ FOOTER ═════════════════════════════════════════════════════ */
footer{
  text-align:center;padding:20px 48px;
  color:var(--text3);font-size:11px;
  border-top:1px solid var(--border);
  background:var(--bg2);margin-top:12px;
  display:flex;align-items:center;justify-content:center;gap:16px
}
footer a{color:var(--accent2);text-decoration:none}
.footer-sep{color:var(--border2)}

.bx-unk{display:inline-block;padding:2px 8px;border-radius:4px;font-size:11px;font-weight:700;background:rgba(180,120,255,.15);color:#c9a0ff;border:1px solid rgba(180,120,255,.35)}
.c-unk{color:#c9a0ff}
.card.c-unk{border-top:2px solid #c9a0ff}
.mini-table{width:100%;border-collapse:collapse;font-size:12px}
.mini-table th{text-align:left;padding:6px 10px;color:var(--muted,#7d8590);font-weight:600;border-bottom:1px solid rgba(255,255,255,.08)}
.mini-table td{padding:6px 10px;border-bottom:1px solid rgba(255,255,255,.05);vertical-align:top;word-break:break-word}
.note-list{padding:10px 18px;font-size:12px;line-height:1.7}
'@

$Script:HtmlLogo = @'
  <div style="display:flex;align-items:flex-end;gap:0"><pre class="logo">███████╗██████╗ ██╗ ██████╗██╗   ██╗ ██████╗██╗  ██╗███████╗ ██████╗██╗  ██╗
██╔════╝██╔══██╗██║██╔════╝╚██╗ ██╔╝██╔════╝██║  ██║██╔════╝██╔════╝██║ ██╔╝
███████╗██████╔╝██║██║      ╚████╔╝ ██║     ███████║█████╗  ██║     █████╔╝ 
╚════██║██╔═══╝ ██║██║       ╚██╔╝  ██║     ██╔══██║██╔══╝  ██║     ██╔═██╗ 
███████║██║     ██║╚██████╗   ██║   ╚██████╗██║  ██║███████╗╚██████╗██║  ██╗
╚══════╝╚═╝     ╚═╝ ╚═════╝   ╚═╝    ╚═════╝╚═╝  ╚═╝╚══════╝ ╚═════╝╚═╝  ╚═╝</pre><svg xmlns="http://www.w3.org/2000/svg" viewBox="9.39 8.477 484.197 428.149" style="width:80px;height:80px;margin-left:28px;align-self:flex-end;filter:drop-shadow(0 0 12px rgba(0,212,255,.4));flex-shrink:0"><path d="m347.015 235.334 42.877-112.525 67.515 25.727-42.877 112.524z" fill="#a8ce81"/><path d="m303.267 350.143 42.92-112.634 67.514 25.726-42.919 112.634z" fill="#fddb1d"/><path d="m263.921 207.033 42.879-112.525 67.406 25.685-42.877 112.525z" fill="#ef7066"/><path d="m220.505 320.972 42.588-111.764 67.406 25.685-42.588 111.764z" fill="#6eaed7"/><path d="m415.69 247.559c-12.962-10.418-30.606-21.623-53.002-30.158-1.455-.43-2.827-1.077-4.131-1.574l33.307-87.41c1.755.295 3.277.875 4.893 1.864 22.194 8.083 39.661 19.097 52.64 29.147zm-44.284 116.221a216.14 216.14 0 0 0 -53.045-30.048c-1.496-.321-2.91-.86-4.131-1.574l34.136-89.586c1.673.513 3.236.984 4.893 1.865 22.153 8.192 39.62 19.206 52.392 29.8zm122.181-212.166s-25.485-37.351-81.827-59.07c-56.66-21.216-98.7-15.447-98.482-15.364l-15.038 39.466c-.135-.3 27.632-5.533 68.583 3.971l-33.597 88.172c-41.045-9.913-68.776-3.795-68.693-4.013l-10.29 27.33s27.736-7.111 69.123 2.558l-34.717 91.108c-33.74-8.499-58.772-7.828-67.506-6.798l-14.5 38.052c10.873-1.087 47.89-2.17 95.075 15.809 56.467 21.392 82.284 57.873 82.408 57.547zm-241.467-32.87 14.747-38.705 41.45-2.259-14.748 38.705zm-91.514 240.162 14.748-38.704 41.45-2.259-14.5 38.052zm16.364-42.944 13.38-35.117 41.492-2.367-13.423 35.225zm60.11-157.752 13.382-35.118 41.45-2.259-13.381 35.117zm-30.034 78.821 13.381-35.116 41.45-2.26-13.381 35.117zm-15.038 39.466 13.38-35.117 41.45-2.26-13.38 35.117zm30.035-78.823 13.422-35.225 41.45-2.259-13.423 35.225zm-10.213-90.174 11.476-30.115 40.145-2.756-11.766 30.876zm-110.927-84.974 4.93-12.937 16.36-1.112-4.93 12.937zm76.852 67.881 8.99-23.592 35.117-2.306-9.03 23.7zm-28.691-20.768 6.835-17.94 28.455-1.483-6.836 17.94zm-24.068-24.734 5.469-14.351 23.495-.884-5.179 13.59zm40.932 183.057 11.476-30.115 39.855-1.995-11.475 30.115zm-110.927-84.974 4.93-12.938 16.36-1.111-5.178 13.59zm76.852 67.881 9.031-23.7 35.077-2.198-9.032 23.7zm-28.691-20.769 6.835-17.938 28.455-1.484-6.835 17.939zm-24.067-24.734 5.22-13.698 23.743-1.536-5.179 13.59zm41.222 182.297 11.475-30.115 40.145-2.757-11.475 30.116zm-110.927-84.974 5.178-13.59 16.112-.46-4.93 12.938zm77.1 67.229 8.74-22.94 35.119-2.307-8.783 23.05zm-28.691-20.769 6.587-17.287 28.454-1.483-6.587 17.286zm-24.026-24.843 5.178-13.59 23.495-.883-5.178 13.59z" fill="#000101"/><path d="m114.017 84.174 4.889-12.83 17.411-1.582-4.888 12.829zm88.133 61.472 9.529-25.006 32.364-1.612-9.28 24.353zm-34.836-17.383 7.913-20.766 29.355-1.887-7.913 20.766zm-29.271-19.247 6.049-15.873 22.733-1.173-6.007 15.764zm-50.589-48.909 4.102-10.763 12.995-.776-4.101 10.764zm11.525 63.532 4.93-12.938 17.411-1.583-4.93 12.938zm88.133 61.472 9.57-25.114 32.612-2.265-9.528 25.006zm-34.588-18.035 7.664-20.113 29.397-1.996-7.954 20.874zm-29.478-18.703 6.007-15.764 22.734-1.174-5.758 15.112zm-50.63-48.8 4.392-11.525 12.995-.775-4.392 11.524z" fill="#ef7066"/><path d="m68.115 204.635 4.93-12.937 17.122-.822-4.93 12.938zm87.844 62.234 9.57-25.114 32.653-2.374-9.57 25.114zm-34.547-18.144 7.913-20.766 29.107-1.235-7.664 20.113zm-29.229-19.355 5.717-15.004 22.733-1.173-5.717 15.003zm-50.92-48.04 4.391-11.524 12.995-.776-4.35 11.416zm11.814 62.77 4.93-12.937 17.122-.822-4.93 12.938zm88.133 61.473 9.28-24.353 32.654-2.374-9.57 25.115zm-34.836-17.383 7.913-20.765 29.397-1.996-7.955 20.874zm-29.229-19.355 5.717-15.004 23.023-1.934-6.007 15.764zm-50.631-48.801 4.102-10.763 12.995-.775-4.101 10.763z" fill="#6eaed7"/></svg></div></div>
'@


# ════════════════════════════════════════════════════════════════
#  COUNTS (single definition shared by console, HTML and JSON; 'Report' rows are excluded)
# ════════════════════════════════════════════════════════════════
function Get-ResultCounts {
    $r = @($Script:Results | Where-Object { $_.Sec -ne 'Report' })
    return [PSCustomObject]@{
        Total   = $r.Count
        Ok      = @($r | Where-Object { $_.St -eq 'OK' }).Count
        Warn    = @($r | Where-Object { $_.St -eq 'WARN' }).Count
        Error   = @($r | Where-Object { $_.St -eq 'ERROR' }).Count
        Skip    = @($r | Where-Object { $_.St -eq 'SKIP' }).Count
        Unknown = @($r | Where-Object { $_.St -eq 'UNKNOWN' }).Count
    }
}

function ConvertTo-HtmlText {
    param($Value)
    return [System.Net.WebUtility]::HtmlEncode("$Value")
}

function Get-StatusBadgeHtml {
    param([string]$St)
    switch ($St) {
        'OK' { '<span class="bx bx-ok">OK</span>' }
        'GOOD' { '<span class="bx bx-ok">GOOD</span>' }
        'WARN' { '<span class="bx bx-warn">WARN</span>' }
        'MEDIUM' { '<span class="bx bx-warn">MEDIUM</span>' }
        'ERROR' { '<span class="bx bx-err">ERROR</span>' }
        'CRITICAL' { '<span class="bx bx-err">CRITICAL</span>' }
        'SKIP' { '<span class="bx bx-skip">SKIPPED</span>' }
        'UNKNOWN' { '<span class="bx bx-unk">UNKNOWN</span>' }
        default { '<span class="bx bx-info">INFO</span>' }
    }
}

function Get-StatusBackground {
    param([string]$St)
    switch ($St) {
        { $_ -in 'OK', 'GOOD' } { 'var(--ok-bg)' }
        { $_ -in 'WARN', 'MEDIUM' } { 'var(--warn-bg)' }
        { $_ -in 'ERROR', 'CRITICAL' } { 'var(--err-bg)' }
        'SKIP' { 'var(--skip-bg)' }
        default { 'var(--bg3)' }
    }
}

function New-HTMLReport {
    param([string]$File)
    $end = if ($Script:EndTime) { $Script:EndTime } else { Get-Date }
    $dur = Format-Duration ($end - $Script:StartTime)
    $s = $Script:Sante
    $c = Get-ResultCounts
    $sCss = switch ($s.Label) { 'GOOD' { 'ok' } 'MEDIUM' { 'warn' } default { 'err' } }

    $siRows = New-Object System.Text.StringBuilder
    foreach ($k in $Script:SysInfo.Keys) {
        [void]$siRows.Append("<tr><td class='si-key'>$(ConvertTo-HtmlText $k)</td><td class='si-val'>$(ConvertTo-HtmlText $Script:SysInfo[$k])</td></tr>")
    }
    $healthRows = New-Object System.Text.StringBuilder
    foreach ($h in $Script:Health) {
        [void]$healthRows.Append("<tr style='background:$(Get-StatusBackground $h.St)'><td class='h-comp'>$(ConvertTo-HtmlText $h.Comp)</td><td class='h-val'>$(ConvertTo-HtmlText $h.Val)</td><td class='h-det'>$(ConvertTo-HtmlText $h.Det)</td><td>$(Get-StatusBadgeHtml $h.St)</td></tr>")
    }
    $opsRows = New-Object System.Text.StringBuilder
    $lastSec = ''
    foreach ($r in @($Script:Results | Where-Object { $_.Sec -ne 'Report' })) {
        if ($r.Sec -ne $lastSec -and $r.Sec -ne '') {
            [void]$opsRows.Append("<tr class='sec-row'><td colspan='4'>$(ConvertTo-HtmlText $r.Sec)</td></tr>")
            $lastSec = $r.Sec
        }
        [void]$opsRows.Append("<tr style='background:$(Get-StatusBackground $r.St)'><td class='t-time'>$($r.Time.ToString('HH:mm:ss'))</td><td class='t-op'>$(ConvertTo-HtmlText $r.Op)</td><td>$(Get-StatusBadgeHtml $r.St)</td><td class='t-det'>$(ConvertTo-HtmlText $r.Data)</td></tr>")
    }

    # Storage classification (one row per volume: every decision is verifiable)
    $stRows = New-Object System.Text.StringBuilder
    foreach ($v in @($Script:Inventory | Where-Object { $_ })) {
        $cl = $v.Class
        $trim = if ($cl -and $null -ne $cl.TrimSupported) { "$($cl.TrimSupported)" } else { 'n/a' }
        $ev = if ($cl) { ($cl.Evidence -join '; ') } else { '' }
        [void]$stRows.Append("<tr><td>$(ConvertTo-HtmlText "$($v.DriveLetter):")</td><td>$(ConvertTo-HtmlText "#$($v.DiskNumber) $(if ($cl) { $cl.Name })")</td><td>$(ConvertTo-HtmlText $(if ($cl) { $cl.Type } else { 'n/a' }))</td><td>$(ConvertTo-HtmlText $(if ($cl) { $cl.Confidence } else { 'n/a' }))</td><td>$(ConvertTo-HtmlText $(if ($cl) { $cl.BusType } else { 'n/a' }))</td><td>$(ConvertTo-HtmlText $trim)</td><td>$(ConvertTo-HtmlText $v.Plan.Action)</td><td>$(ConvertTo-HtmlText $v.Plan.Reason)</td><td>$(ConvertTo-HtmlText $ev)</td></tr>")
    }
    # DISM / SFC details
    $rpRows = New-Object System.Text.StringBuilder
    foreach ($k in 'Check', 'Scan', 'Restore', 'Verify', 'ComponentCleanup') {
        if ($Script:DismInfo.Contains($k) -and $Script:DismInfo[$k] -is [hashtable]) {
            $d = $Script:DismInfo[$k]
            [void]$rpRows.Append("<tr><td>DISM $(ConvertTo-HtmlText $k)</td><td>$(ConvertTo-HtmlText $d.State)</td><td>$(ConvertTo-HtmlText $d.ExitCode)</td><td>$(ConvertTo-HtmlText $d.Hresult)</td><td>$(ConvertTo-HtmlText $d.Seconds)</td><td>$(ConvertTo-HtmlText "$($d.Reason) $($d.NextAction)")</td></tr>")
        }
    }
    if ($Script:SfcInfo) { [void]$rpRows.Append("<tr><td>SFC</td><td>$(ConvertTo-HtmlText $Script:SfcInfo.State)</td><td>$(ConvertTo-HtmlText $Script:SfcInfo.ExitCode)</td><td></td><td>$(ConvertTo-HtmlText $Script:SfcInfo.Seconds)</td><td>$(ConvertTo-HtmlText $Script:SfcInfo.Reason)</td></tr>") }
    $notes = New-Object System.Text.StringBuilder
    foreach ($n in $Script:Notes) { [void]$notes.Append("<li>$(ConvertTo-HtmlText $n)</li>") }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<!DOCTYPE html>')
    [void]$sb.AppendLine('<html lang="en">')
    [void]$sb.AppendLine('<head>')
    [void]$sb.AppendLine('<meta charset="UTF-8">')
    [void]$sb.AppendLine('<meta name="viewport" content="width=device-width,initial-scale=1">')
    [void]$sb.AppendLine("<title>SpicyCheck by Nephren - $(ConvertTo-HtmlText $env:COMPUTERNAME) - $(Get-Date -Format 'dd/MM/yyyy')</title>")
    [void]$sb.AppendLine('<style>')
    [void]$sb.AppendLine($Script:HtmlCss)
    [void]$sb.AppendLine('</style>')
    [void]$sb.AppendLine('</head>')
    [void]$sb.AppendLine('<body>')
    [void]$sb.AppendLine('<header>')
    [void]$sb.AppendLine("  $($Script:HtmlLogo)")
    [void]$sb.AppendLine("  <div class=`"logo-sub`">by <b>Nephren</b> &nbsp;&#8212;&nbsp; Windows 11 Maintenance &nbsp;&#8212;&nbsp; V$(ConvertTo-HtmlText $Script:Version)</div>")
    [void]$sb.AppendLine('  <div class="meta-bar">')
    [void]$sb.AppendLine("    <span><span class=`"meta-dot`"></span> $(ConvertTo-HtmlText (Get-Date -Format 'dddd dd MMMM yyyy'))</span>")
    [void]$sb.AppendLine("    <span><b>$(Get-Date -Format 'HH:mm:ss')</b></span>")
    [void]$sb.AppendLine("    <span>Machine: <b>$(ConvertTo-HtmlText $env:COMPUTERNAME)</b></span>")
    [void]$sb.AppendLine("    <span>User: <b>$(ConvertTo-HtmlText $env:USERNAME)</b></span>")
    [void]$sb.AppendLine("    <span>Duration: <b>$dur</b></span>")
    [void]$sb.AppendLine('  </div>')
    [void]$sb.AppendLine('</header>')
    [void]$sb.AppendLine("<div class=`"score-bar score-$sCss`">")
    [void]$sb.AppendLine('  <span class="score-label">Overall Status</span>')
    [void]$sb.AppendLine("  <span class=`"score-pill $sCss`">&#9679; $($s.Label) &nbsp;$($s.Score)/100</span>")
    [void]$sb.AppendLine("  <span class=`"score-counts`"><b>$($s.Good)</b> OK &nbsp;&#183;&nbsp; <b>$($s.Medium)</b> Medium &nbsp;&#183;&nbsp; <b>$($s.Critical)</b> Critical &nbsp;&#183;&nbsp; <b>$($s.Unknown)</b> Unknown (health)</span>")
    [void]$sb.AppendLine('</div>')
    [void]$sb.AppendLine('<div class="cards">')
    foreach ($card in @(
            @('c-blue', $c.Total, 'Operations'), @('c-ok', $c.Ok, 'Successes'), @('c-warn', $c.Warn, 'Warnings'),
            @('c-err', $c.Error, 'Errors'), @('c-skip', $c.Skip, 'Skipped'), @('c-unk', $c.Unknown, 'Unknown'),
            @('c-ok', $s.Good, 'Health OK'), @('c-warn', $s.Medium, 'Health Medium'), @('c-err', $s.Critical, 'Health Crit.'), @('c-pur', $dur, 'Duration'))) {
        [void]$sb.AppendLine("  <div class=`"card $($card[0])`"><div class=`"v $($card[0])`">$($card[1])</div><div class=`"l`">$($card[2])</div></div>")
    }
    [void]$sb.AppendLine('</div>')
    [void]$sb.AppendLine('<main>')
    [void]$sb.AppendLine('  <div class="row2">')
    [void]$sb.AppendLine('    <div class="panel"><div class="panel-hdr"><div class="panel-hdr-icon blue">&#9776;</div><span class="panel-title">System Information</span></div>')
    [void]$sb.AppendLine("      <table class=`"si-table`">$($siRows.ToString())</table></div>")
    [void]$sb.AppendLine("    <div class=`"panel`"><div class=`"panel-hdr`"><div class=`"panel-hdr-icon green`">&#10003;</div><span class=`"panel-title`">Health Diagnostics</span><span class=`"panel-count`">$($Script:Health.Count) tests</span></div>")
    [void]$sb.AppendLine("      <table class=`"health-table`"><tbody>$($healthRows.ToString())</tbody></table></div>")
    [void]$sb.AppendLine('  </div>')
    if ($stRows.Length -gt 0) {
        [void]$sb.AppendLine('  <div class="panel"><div class="panel-hdr"><div class="panel-hdr-icon blue">&#9707;</div><span class="panel-title">Storage Classification &amp; Optimization Decision</span></div>')
        [void]$sb.AppendLine("    <table class=`"mini-table`"><thead><tr><th>Volume</th><th>Disk</th><th>Type</th><th>Confidence</th><th>Bus</th><th>TRIM</th><th>Action</th><th>Reason</th><th>Evidence</th></tr></thead><tbody>$($stRows.ToString())</tbody></table></div>")
    }
    if ($rpRows.Length -gt 0) {
        [void]$sb.AppendLine('  <div class="panel"><div class="panel-hdr"><div class="panel-hdr-icon purple">&#9881;</div><span class="panel-title">DISM / SFC Details</span></div>')
        [void]$sb.AppendLine("    <table class=`"mini-table`"><thead><tr><th>Step</th><th>State</th><th>Exit code</th><th>HRESULT</th><th>Seconds</th><th>Reason / next action</th></tr></thead><tbody>$($rpRows.ToString())</tbody></table></div>")
    }
    [void]$sb.AppendLine('  <div class="panel"><div class="panel-hdr"><div class="panel-hdr-icon purple">&#9654;</div><span class="panel-title">Operations Detail</span>')
    [void]$sb.AppendLine("    <span class=`"panel-count`">$($c.Total) operations</span></div>")
    [void]$sb.AppendLine("    <table class=`"ops-table`"><thead><tr><th>Time</th><th>Operation</th><th>Status</th><th>Detail</th></tr></thead><tbody>$($opsRows.ToString())</tbody></table></div>")
    if ($notes.Length -gt 0) { [void]$sb.AppendLine("  <div class=`"panel`"><div class=`"panel-hdr`"><span class=`"panel-title`">Notes</span></div><ul class=`"note-list`">$($notes.ToString())</ul></div>") }
    [void]$sb.AppendLine('</main>')
    [void]$sb.AppendLine('<footer>')
    [void]$sb.AppendLine("  <span>SpicyCheck <b>by Nephren</b> &mdash; V$(ConvertTo-HtmlText $Script:Version)</span><span class=`"footer-sep`">|</span><span>$(ConvertTo-HtmlText $env:COMPUTERNAME)</span>")
    [void]$sb.AppendLine("  <span class=`"footer-sep`">|</span><span>Log: <code>$(ConvertTo-HtmlText $Script:LogFile)</code></span>")
    [void]$sb.AppendLine("  <span class=`"footer-sep`">|</span><span>JSON: <code>$(ConvertTo-HtmlText $Script:JsonPath)</code></span>")
    [void]$sb.AppendLine('</footer>')
    [void]$sb.AppendLine('</body>')
    [void]$sb.AppendLine('</html>')

    Write-TextFileAtomic -Path $File -Content $sb.ToString()
    return $File
}


# ════════════════════════════════════════════════════════════════
#  SCORE + JSON REPORT (always written)
# ════════════════════════════════════════════════════════════════
$Script:ReportStatus = @{
    Html = @{ Path = ''; Status = 'NotRun'; Error = '' }
    Json = @{ Path = ''; Status = 'NotRun'; Error = '' }
}
$Script:EndTime = $null

function Update-Sante {
    $Script:Sante = Get-SanteSummary $Script:Health $Script:Results
}

function Get-FinalStatus {
    param([switch]$Aborted)
    if ($Aborted -or $Script:Fatal) { return 'Aborted' }
    $c = Get-ResultCounts
    if ($c.Error -gt 0 -or $Script:ReportStatus.Html.Status -eq 'Failed') { return 'CompletedWithErrors' }
    return 'Completed'
}

function ConvertTo-DiskObject {
    param($Cls)
    if ($null -eq $Cls) { return $null }
    return [ordered]@{
        DiskNumber = $Cls.DiskNumber; Name = $Cls.Name; Type = $Cls.Type; Confidence = $Cls.Confidence; BusType = $Cls.BusType
        MediaType = $Cls.MediaType; Spindle = $Cls.Spindle; SeekPenalty = $Cls.SeekPenalty; TrimSupported = $Cls.TrimSupported
        External = $Cls.External; Removable = $Cls.Removable; Evidence = @($Cls.Evidence); DefaultAction = $Cls.Action
        Reason = $Cls.Reason; CollectionNotes = @($Cls.CollectionNotes)
    }
}

function New-ReportObject {
    param([string]$Status)
    $end = if ($Script:EndTime) { $Script:EndTime } else { Get-Date }
    $s = $Script:Sante
    if ($null -eq $s) { $s = Get-SanteSummary $Script:Health $Script:Results }
    $c = Get-ResultCounts
    $os = $null
    try { $os = @(Get-CachedCim 'Win32_OperatingSystem')[0] } catch { $os = $null }
    $si = [ordered]@{}
    foreach ($k in $Script:SysInfo.Keys) { $si[$k] = "$($Script:SysInfo[$k])" }
    $results = @()
    foreach ($r in @($Script:Results | Where-Object { $_.Sec -ne 'Report' })) {
        $results += [ordered]@{ Operation = $r.Op; Status = $r.St; Detail = $r.Data; Section = $r.Sec; Time = $r.Time.ToString('o'); Extra = $r.Extra }
    }
    $health = @()
    foreach ($h in $Script:Health) { $health += [ordered]@{ Component = $h.Comp; Value = $h.Val; Status = $h.St; Detail = $h.Det } }
    $vols = @()
    foreach ($v in @($Script:Inventory | Where-Object { $_ })) {
        $vols += [ordered]@{
            DriveLetter = $v.DriveLetter; Label = $v.Label; FileSystem = $v.FileSystem; DriveType = $v.DriveType
            SizeBytes = $v.Size; FreeBytes = $v.SizeRemaining; HealthStatus = $v.HealthStatus; DiskNumber = $v.DiskNumber
            LockState = $v.LockState; IsReadOnly = $v.IsReadOnly
            Plan = [ordered]@{ Action = $v.Plan.Action; Reason = $v.Plan.Reason; Level = $v.Plan.Level }
        }
    }
    $disks = @()
    foreach ($k in @($Script:DiskClassCache.Keys | Sort-Object { [int]$_ })) { $disks += (ConvertTo-DiskObject $Script:DiskClassCache[$k]) }
    $dism = [ordered]@{}
    foreach ($k in $Script:DismInfo.Keys) { $dism[$k] = $Script:DismInfo[$k] }
    $ver = $PSVersionTable.PSVersion.ToString()
    return [ordered]@{
        SchemaVersion   = $Script:SchemaVersion
        Script          = [ordered]@{ Name = 'SpicyCheck'; Version = $Script:Version }
        Status          = $Status
        Partial         = ($Status -eq 'Aborted')
        StartedAt       = $Script:StartTime.ToString('o')
        EndedAt         = $end.ToString('o')
        DurationSeconds = [math]::Round(($end - $Script:StartTime).TotalSeconds, 1)
        Host            = [ordered]@{
            ComputerName = $env:COMPUTERNAME; UserName = $env:USERNAME; IsElevated = $true
            PowerShellVersion = $ver; PowerShellEdition = "$($PSVersionTable.PSEdition)"
            WindowsCaption = $(if ($os) { "$($os.Caption)" } else { '' }); WindowsVersion = $(if ($os) { "$($os.Version)" } else { '' })
            WindowsBuild = $(if ($os) { "$($os.BuildNumber)" } else { '' }); WindowsUILanguage = (Get-UICulture).Name
        }
        Parameters      = [ordered]@{
            SkipCleanup = [bool]$SkipCleanup; SkipRepair = [bool]$SkipRepair; SkipOptimization = [bool]$SkipOptimization; Silent = [bool]$Silent
            ExportJSON = [bool]$ExportJSON; ExportJSONNote = 'Deprecated: accepted but ignored, the JSON report is always written'
            SelfTest = [bool]$SelfTest; AllowExternalDefrag = [bool]$AllowExternalDefrag
        }
        SystemInfo      = $si
        Health          = [ordered]@{
            Score = $s.Score; Label = $s.Label; Model = $s.Model
            Components = [ordered]@{ Good = $s.Good; Medium = $s.Medium; Critical = $s.Critical; Unknown = $s.Unknown }
            Steps = [ordered]@{ Ok = $s.StepsOk; Warn = $s.StepsWarn; Error = $s.StepsError; Unknown = $s.StepsUnknown; Skip = $s.StepsSkip }
            Items = $health
        }
        Counts          = [ordered]@{ Total = $c.Total; Ok = $c.Ok; Warn = $c.Warn; Error = $c.Error; Skip = $c.Skip; Unknown = $c.Unknown }
        Results         = $results
        Volumes         = $vols
        Disks           = $disks
        GlobalTrim      = $(if ($Script:GlobalTrim) { [ordered]@{ NtfsDisableDeleteNotify = $Script:GlobalTrim.Ntfs; ReFSDisableDeleteNotify = $Script:GlobalTrim.ReFS } } else { $null })
        Dism            = $dism
        Sfc             = $Script:SfcInfo
        Files           = [ordered]@{ Log = $Script:LogFile; DismLog = $Script:DismLog; Html = $Script:ReportPath; Json = $Script:JsonPath }
        Reports         = [ordered]@{
            Html = [ordered]@{ Path = $Script:ReportStatus.Html.Path; Status = $Script:ReportStatus.Html.Status; Error = $Script:ReportStatus.Html.Error }
            Json = [ordered]@{ Path = $Script:JsonPath; Status = $Script:ReportStatus.Json.Status; Error = $Script:ReportStatus.Json.Error }
        }
        Notes           = @($Script:Notes.ToArray())
        Error           = $(if ($Script:Fatal) { [ordered]@{ Message = "$($Script:Fatal.Exception.Message)"; Type = "$($Script:Fatal.Exception.GetType().FullName)"; ScriptLine = $(if ($Script:Fatal.InvocationInfo) { $Script:Fatal.InvocationInfo.ScriptLineNumber } else { $null }); Position = $(if ($Script:Fatal.InvocationInfo) { "$($Script:Fatal.InvocationInfo.PositionMessage)" } else { '' }) } } else { $null })
    }
}

function Write-JsonReport {
    param([string]$Status)
    $Script:ReportStatus.Json.Path = $Script:JsonPath
    try {
        $Script:ReportStatus.Json.Status = 'Written'
        $obj = New-ReportObject -Status $Status
        $json = ConvertTo-Json -InputObject $obj -Depth 10
        Write-TextFileAtomic -Path $Script:JsonPath -Content $json
        $null = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($Script:JsonPath, $Script:Utf8NoBom))
        $Script:JsonWritten = $true
        Write-Log "JSON report written and re-read OK: $($Script:JsonPath) (Status=$Status)" 'OK'
        return $true
    } catch {
        $Script:ReportStatus.Json.Status = 'Failed'
        $Script:ReportStatus.Json.Error = $_.Exception.Message
        Write-Log "JSON report FAILED: $($_.Exception.Message)" 'ERROR'
        wc "  ! JSON report could not be written: $($_.Exception.Message)" Red
        return $false
    }
}

# ════════════════════════════════════════════════════════════════
#  FINAL CONSOLE SUMMARY
# ════════════════════════════════════════════════════════════════
function Write-Summary {
    param([string]$Status)
    $s = $Script:Sante
    $c = Get-ResultCounts
    $col = switch ($s.Label) { 'GOOD' { 'Green' } 'MEDIUM' { 'Yellow' } default { 'Red' } }
    wc ''
    Write-BoxTop
    Write-BoxTitle 'MAINTENANCE SUMMARY' Cyan
    Write-BoxSep
    Write-BoxLine "  Overall status : $($s.Label)   (score $($s.Score)/100)   Run status: $Status" $col
    Write-BoxLine "  Operations: $($c.Total)   OK: $($c.Ok)   WARN: $($c.Warn)   ERROR: $($c.Error)   SKIP: $($c.Skip)   UNKNOWN: $($c.Unknown)" White
    Write-BoxLine "  Health: GOOD $($s.Good)   MEDIUM $($s.Medium)   CRITICAL $($s.Critical)   UNKNOWN $($s.Unknown)" White
    Write-BoxLine "  Duration: $(Format-Duration (($(if ($Script:EndTime) { $Script:EndTime } else { Get-Date })) - $Script:StartTime))" DarkGray
    Write-BoxThin
    $last = ''
    foreach ($r in @($Script:Results | Where-Object { $_.Sec -ne 'Report' })) {
        if ($r.Sec -ne $last) { Write-BoxSectionSep $r.Sec; $last = $r.Sec }
        Write-BoxDetailLine $r.Op $r.Data $r.St
    }
    Write-BoxSectionSep 'Reports'
    $hs = switch ($Script:ReportStatus.Html.Status) { 'Written' { 'OK' } 'Failed' { 'ERROR' } default { 'SKIP' } }
    $js = switch ($Script:ReportStatus.Json.Status) { 'Written' { 'OK' } 'Failed' { 'ERROR' } default { 'SKIP' } }
    Write-BoxDetailLine 'HTML report' $(if ($Script:ReportStatus.Html.Error) { $Script:ReportStatus.Html.Error } else { $Script:ReportPath }) $hs
    Write-BoxDetailLine 'JSON report' $(if ($Script:ReportStatus.Json.Error) { $Script:ReportStatus.Json.Error } else { $Script:JsonPath }) $js
    Write-BoxThin
    Write-BoxLine "  Log : $($Script:LogFile)" DarkGray
    foreach ($n in $Script:Notes) { Write-BoxLine "  Note: $n" DarkGray }
    Write-BoxBot
}


# ════════════════════════════════════════════════════════════════
#  SELFTEST  (strictly non-destructive; pure-function tests on FR+EN samples + read-only environment probes)
# ════════════════════════════════════════════════════════════════
function Add-TestResult {
    param([string]$Name, [ValidateSet('PASS', 'FAIL', 'SKIP')][string]$Result, [string]$Detail = '')
    $Script:TestTotal++
    switch ($Result) { 'PASS' { $Script:TestPass++ } 'FAIL' { $Script:TestFail++ } }
    $Script:TestResults.Add([ordered]@{ Name = $Name; Result = $Result; Detail = $Detail })
    $st = switch ($Result) { 'PASS' { 'OK' } 'FAIL' { 'ERROR' } default { 'SKIP' } }
    Write-StepLine $Name $(if ($Detail) { $Detail } else { $Result }) $st
    Write-Log "SelfTest $Result : $Name $Detail" $(if ($Result -eq 'FAIL') { 'ERROR' } else { 'INFO' })
}

function Assert-Equal {
    param([string]$Name, $Got, $Expected)
    if ("$Got" -eq "$Expected") { Add-TestResult $Name 'PASS' "= $Expected" } else { Add-TestResult $Name 'FAIL' "got '$Got', expected '$Expected'" }
}

function Assert-True {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { Add-TestResult $Name 'PASS' $Detail } else { Add-TestResult $Name 'FAIL' $Detail }
}

function Invoke-SelfTest {
    wc ''
    Write-BoxTop; Write-BoxTitle "SELFTEST - SpicyCheck v$($Script:Version)" Cyan; Write-BoxBot
    $Script:TestTotal = 0; $Script:TestPass = 0; $Script:TestFail = 0; $Script:TestResults.Clear()

    # ── 1. Environment (read-only probes that actually RUN the tools) ──
    wc ''; wc "    -- ENVIRONMENT $('-' * 61)" DarkGray
    Assert-True 'PowerShell >= 5.1' ($PSVersionTable.PSVersion -ge [version]'5.1') "$($PSVersionTable.PSVersion) $($PSVersionTable.PSEdition)"
    Assert-True 'Elevated session' ((New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))
    Assert-True 'Report folder writable' (Test-Path -LiteralPath $Script:Root) $Script:Root
    foreach ($exe in 'dism.exe', 'sfc.exe', 'bcdedit.exe', 'fsutil.exe', 'ipconfig.exe') {
        Assert-True "Binary present: $exe" (Test-Path -LiteralPath (Get-SystemExe $exe)) (Get-SystemExe $exe)
    }
    $r = Invoke-NativeCapture (Get-SystemExe 'dism.exe') '/?' 60
    Assert-True 'dism.exe runs (/?)' ($r.Started -and $r.ExitCode -eq 0 -and $r.Text.Length -gt 20) "exit=$($r.ExitCode), $($r.Text.Length) chars"
    $r = Invoke-NativeCapture (Get-SystemExe 'bcdedit.exe') '/enum' 60
    Assert-True 'bcdedit /enum runs (read-only)' ($r.Started -and $r.ExitCode -eq 0 -and $r.Text -match '\{bootmgr\}') "exit=$($r.ExitCode)"
    $r = Invoke-NativeCapture (Get-SystemExe 'fsutil.exe') 'behavior query DisableDeleteNotify' 30
    $tg = Get-TrimGlobalState $r.Text
    Assert-True 'fsutil TRIM state parsed (numeric)' ($r.ExitCode -eq 0 -and $tg.Parsed) "NTFS=$($tg.Ntfs) ReFS=$($tg.ReFS)"
    foreach ($cmd in 'Get-Volume', 'Get-Partition', 'Get-Disk', 'Get-PhysicalDisk', 'Optimize-Volume', 'Clear-RecycleBin', 'Clear-DnsClientCache', 'Get-NetAdapter', 'Get-NetRoute', 'Get-WinEvent', 'Get-ScheduledTask', 'Repair-WindowsImage') {
        Assert-True "Cmdlet available: $cmd" ($null -ne (Get-Command $cmd -ErrorAction SilentlyContinue))
    }
    foreach ($cls in 'Win32_OperatingSystem', 'Win32_ComputerSystem', 'Win32_BIOS', 'Win32_Processor', 'Win32_VideoController', 'Win32_DiskDrive') {
        try { $n = @(Get-CimInstance -ClassName $cls -ErrorAction Stop).Count; Assert-True "CIM class queryable: $cls" ($n -gt 0) "$n instance(s)" } catch { Add-TestResult "CIM class queryable: $cls" 'FAIL' $_.Exception.Message }
    }
    try { $n = @(Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop).Count; Assert-True 'CIM class queryable: Win32_PhysicalMemory' $true "$n module(s)" } catch { Add-TestResult 'CIM class queryable: Win32_PhysicalMemory' 'FAIL' $_.Exception.Message }
    try { $n = @(Get-CimInstance -Namespace root/microsoft/windows/storage -ClassName MSFT_PhysicalDisk -ErrorAction Stop).Count; Assert-True 'CIM class queryable: MSFT_PhysicalDisk' ($n -gt 0) "$n disk(s)" } catch { Add-TestResult 'CIM class queryable: MSFT_PhysicalDisk' 'FAIL' $_.Exception.Message }
    Assert-True 'Native IOCTL helper compiles' (Initialize-NativeDiskQuery)
    try {
        $sysDisk = (Get-Partition -DriveLetter ($env:SystemDrive.TrimEnd(':')) -ErrorAction Stop).DiskNumber
        $sp = [SpicyDiskQuery]::QueryFlag([int]$sysDisk, 7)
        Assert-True 'IOCTL seek-penalty query on system disk' ($sp -ge 0) "result=$sp (1 = rotational, 0 = not)"
    } catch { Add-TestResult 'IOCTL seek-penalty query on system disk' 'FAIL' $_.Exception.Message }

    # ── 2. DISM verdicts (FR + EN samples) ──
    wc ''; wc "    -- DISM PARSING $('-' * 60)" DarkGray
    $frHealthy = "Outil Gestion et maintenance des images de déploiement`r`nAucun endommagement du magasin de composants n’a été détecté.`r`nL’opération a réussi."
    Assert-Equal 'DISM FR healthy (real sample)' (Get-DismHealthVerdict 0 $frHealthy).State 'Healthy'
    Assert-Equal 'DISM EN healthy' (Get-DismHealthVerdict 0 'No component store corruption detected.').State 'Healthy'
    Assert-Equal 'DISM EN repairable' (Get-DismHealthVerdict 0 'The component store is repairable.').State 'Repairable'
    Assert-Equal 'DISM EN NOT repairable' (Get-DismHealthVerdict 0 'The component store is not repairable.').State 'NonRepairable'
    Assert-Equal 'DISM FR NOT repairable' (Get-DismHealthVerdict 0 "Le magasin de composants n'est pas réparable.").State 'NonRepairable'
    Assert-Equal 'DISM exit 87 -> Failed' (Get-DismHealthVerdict 87 'Error: 87').State 'Failed'
    Assert-Equal 'DISM exit 740 -> Failed' (Get-DismHealthVerdict 740 'Error: 740').State 'Failed'
    Assert-Equal 'DISM truncated output -> Unknown (never OK)' (Get-DismHealthVerdict 0 'Deployment Image Servicing and Management tool').State 'Unknown'
    Assert-Equal 'DISM empty output -> Unknown' (Get-DismHealthVerdict 0 '').State 'Unknown'
    Assert-Equal 'DISM timeout -> Failed' (Get-DismHealthVerdict -1 '' $true $true).State 'Failed'
    Assert-Equal 'DISM exit 3010 is not an error' (Get-DismHealthVerdict 3010 'No component store corruption detected.').State 'Healthy'
    $rv = Get-DismOperationVerdict -2146498529 'Error: 0x800f081f The source files could not be found.'
    Assert-True 'Restore 0x800f081f -> Failed + source hint' ($rv.State -eq 'Failed' -and $rv.Reason -match 'Source files not found')
    Assert-Equal 'Restore success' (Get-DismOperationVerdict 0 'The restore operation completed successfully.').State 'Succeeded'
    Assert-Equal 'Restore exit 3010 success' (Get-DismOperationVerdict 3010 'The operation completed successfully.').State 'Succeeded'
    Assert-Equal 'Restore no message -> Unknown' (Get-DismOperationVerdict 0 'blah').State 'Unknown'
    Assert-Equal 'Restore WSUS 0x800f0954 -> Failed' (Get-DismOperationVerdict 0 'Error: 0x800f0954').State 'Failed'
    Assert-Equal 'AnalyzeComponentStore: No' (Get-DismCleanupRecommendation 'Component Store Cleanup Recommended : No') 'No'
    Assert-Equal 'AnalyzeComponentStore: Yes' (Get-DismCleanupRecommendation 'Component Store Cleanup Recommended : Yes') 'Yes'
    Assert-Equal 'ImageHealthState numeric 1' (ConvertTo-ImageHealthState 1) 'Repairable'
    Assert-Equal 'HRESULT formatting' (ConvertTo-HresultText -2146498529) '0x800F081F'

    # ── 3. SFC verdicts ──
    wc ''; wc "    -- SFC PARSING $('-' * 61)" DarkGray
    Assert-Equal 'SFC FR healthy (garbled OEM, real sample)' (Get-SfcVerdict 0 'Le programme de protection des ressources Windows n  a trouvÚ aucune violation d  intÚgritÚ.').State 'Healthy'
    Assert-Equal 'SFC EN healthy' (Get-SfcVerdict 0 'Windows Resource Protection did not find any integrity violations.').State 'Healthy'
    Assert-Equal 'SFC EN repaired' (Get-SfcVerdict 0 'Windows Resource Protection found corrupt files and successfully repaired them.').State 'Repaired'
    Assert-Equal 'SFC EN unable to fix' (Get-SfcVerdict 0 'Windows Resource Protection found corrupt files but was unable to fix some of them.').State 'NotRepairable'
    Assert-Equal 'SFC EN repair pending' (Get-SfcVerdict 0 'There is a system repair pending which requires reboot to complete.').State 'PendingReboot'
    Assert-Equal 'SFC EN could not perform' (Get-SfcVerdict 0 'Windows Resource Protection could not perform the requested operation.').State 'CouldNotRun'
    Assert-Equal 'SFC unrecognized output -> Unknown (was OK in v7.3.2)' (Get-SfcVerdict 0 'Verification 100% complete.').State 'Unknown'
    Assert-Equal 'SFC timeout -> Failed' (Get-SfcVerdict -1 '' $true $true).State 'Failed'

    # ── 4. Output decoding / cleanup ──
    wc ''; wc "    -- OUTPUT DECODING $('-' * 57)" DarkGray
    Assert-Equal 'UTF-16LE decoding (sfc.exe)' (ConvertFrom-NativeBytes ([System.Text.Encoding]::Unicode.GetBytes("Début n’a"))) "Début n’a"
    Assert-Equal 'UTF-8 decoding' (ConvertFrom-NativeBytes ([System.Text.Encoding]::UTF8.GetBytes('é ok'))) 'é ok'
    try { $oem = [System.Text.Encoding]::GetEncoding(850).GetBytes('détecté'); Assert-Equal 'OEM CP850 decoding (dism.exe)' (ConvertFrom-NativeBytes $oem 850) 'détecté' } catch { Add-TestResult 'OEM CP850 decoding (dism.exe)' 'SKIP' $_.Exception.Message }
    Assert-Equal 'NUL removal' (ConvertTo-CleanOutput "A`0B`0C") 'ABC'
    Assert-Equal 'Progress bars collapsed' (Compress-NativeOutput "[=====      50.0%     ]`r[==========100.0%==========]`r`nAucun x.`r`n") "[==========100.0%==========]`r`nAucun x."

    # ── 5. Disk classification matrix (mock disks) ──
    wc ''; wc "    -- DISK CLASSIFICATION $('-' * 53)" DarkGray
    function New-Ev($bus, $media, $spin, $seek, $trim, $name, $pd = 1, $rem = $false) { [PSCustomObject]@{ DiskNumber = 0; FriendlyName = $name; BusType = $bus; MediaType = $media; SpindleSpeed = $spin; SeekPenalty = $seek; TrimSupported = $trim; PhysicalDiskCount = $pd; RemovableVolume = $rem } }
    $m = @(
        @('NVMe SSD', (New-Ev 'NVMe' 'SSD' 0 $null $null 'Samsung 970 EVO'), 'NVMe-SSD/High/ReTrim'),
        @('SATA SSD (user machine)', (New-Ev 'SATA' 'SSD' 0 $null $null 'Samsung SSD 860 EVO 1TB'), 'SATA-SSD/High/ReTrim'),
        @('HDD 5400 rpm', (New-Ev 'SATA' 'HDD' 5400 $null $null 'ST1000LM035'), 'HDD/High/Defrag'),
        @('HDD 7200 rpm, single source', (New-Ev 'SATA' 'Unspecified' 7200 $null $null 'Generic'), 'HDD/Medium/Defrag'),
        @('SpindleSpeed 4294967295 is NOT an HDD', (New-Ev 'SATA' 'Unspecified' 4294967295 $null $null 'WDC WD10EZEX'), 'Unknown/Low/Skip'),
        @('WD Blue (HDD)', (New-Ev 'SATA' 'HDD' 7200 $true $null 'WD Blue 1TB'), 'HDD/High/Defrag'),
        @('WD Blue (SSD)', (New-Ev 'SATA' 'SSD' 0 $false $null 'WD Blue SA510 SSD'), 'SATA-SSD/High/ReTrim'),
        @('Contradicting sources', (New-Ev 'SATA' 'HDD' 0 $null $null 'X'), 'Unknown/Low/Skip'),
        @('USB SSD with TRIM', (New-Ev 'USB' 'Unspecified' $null $false $true 'Ext SSD'), 'USB-SSD/Medium/ReTrim'),
        @('USB SSD without TRIM', (New-Ev 'USB' 'Unspecified' $null $false $false 'Ext SSD'), 'USB-SSD/Medium/Skip'),
        @('USB HDD (two sources)', (New-Ev 'USB' 'Unspecified' 5400 $true $null 'Ext HDD'), 'USB-HDD/High/Defrag'),
        @('USB flash (removable)', (New-Ev 'USB' 'Unspecified' $null $false $null 'Flash' 1 $true), 'USB-Flash/Medium/Skip'),
        @('SD card', (New-Ev 'SD' 'Unspecified' $null $null $null 'SD'), 'USB-Flash/High/Skip'),
        @('Intel RST / RAID', (New-Ev 'RAID' 'Unspecified' $null $null $null 'Intel RAID 0'), 'RAID/Virtuel/High/Skip'),
        @('Storage Spaces', (New-Ev 'Storage Spaces' 'Unspecified' $null $null $null 'Space'), 'RAID/Virtuel/High/Skip'),
        @('VHDX mounted', (New-Ev 'File Backed Virtual' 'Unspecified' $null $null $null 'Msft Virtual Disk'), 'RAID/Virtuel/High/Skip'),
        @('VM disk, MediaType Unspecified', (New-Ev 'SAS' 'Unspecified' $null $null $null 'Msft Virtual Disk'), 'RAID/Virtuel/High/Skip'),
        @('SCM', (New-Ev 'SCM' 'SCM' $null $null $null 'Optane PMem'), 'SCM/High/Skip'),
        @('Numeric enums (11 / 4)', (New-Ev '11' '4' 0 $null $null 'numeric'), 'SATA-SSD/High/ReTrim')
    )
    foreach ($t in $m) { $c = Resolve-DiskClass $t[1]; $exp = $t[2]; $got = "$($c.Type)/$($c.Confidence)/$($c.Action)"; Assert-Equal "Disk: $($t[0])" $got $exp }

    Assert-True 'Name match: equal names' (Test-DiskNameMatch 'WD My Book 1230' 'wd  my book 1230')
    Assert-True 'Name match: one contains the other' (Test-DiskNameMatch 'WD My Book 1230' 'WD My Book 1230 USB Device')
    Assert-True 'Name match: different disks rejected' (-not (Test-DiskNameMatch 'WD My Book 1230' 'Samsung SSD 860 EVO'))
    Assert-True 'Name match: empty never matches' (-not (Test-DiskNameMatch '' ''))

    # ── 6. Optimization plan matrix ──
    wc ''; wc "    -- OPTIMIZATION PLAN $('-' * 55)" DarkGray
    function New-Vol($dt, $fs, $size = 1000, $free = 500, $lock = 'Unlocked', $ro = $false) { [PSCustomObject]@{ DriveType = $dt; FileSystem = $fs; Size = $size; SizeRemaining = $free; LockState = $lock; IsReadOnly = $ro } }
    $g0 = [PSCustomObject]@{ Ntfs = 0; ReFS = 0 }
    $ssd = Resolve-DiskClass (New-Ev 'SATA' 'SSD' 0 $null $null 'Samsung SSD')
    $hdd = Resolve-DiskClass (New-Ev 'SATA' 'HDD' 5400 $true $null 'HDD')
    $uhdd = Resolve-DiskClass (New-Ev 'USB' 'Unspecified' 5400 $true $null 'Ext HDD')
    Assert-Equal 'Plan: SSD NTFS -> ReTrim' (Get-OptimizationPlan $ssd (New-Vol 'Fixed' 'NTFS') $g0).Action 'ReTrim'
    Assert-Equal 'Plan: HDD NTFS -> Defrag' (Get-OptimizationPlan $hdd (New-Vol 'Fixed' 'NTFS') $g0).Action 'Defrag'
    Assert-Equal 'Plan: HDD < 15% free -> Skip' (Get-OptimizationPlan $hdd (New-Vol 'Fixed' 'NTFS' 1000 100) $g0).Action 'Skip'
    Assert-Equal 'Plan: CD-ROM -> Skip' (Get-OptimizationPlan $ssd (New-Vol 'CD-ROM' '') $g0).Action 'Skip'
    Assert-Equal 'Plan: Removable -> Skip' (Get-OptimizationPlan $ssd (New-Vol 'Removable' 'NTFS') $g0).Action 'Skip'
    Assert-Equal 'Plan: ReFS -> Skip' (Get-OptimizationPlan $ssd (New-Vol 'Fixed' 'ReFS') $g0).Action 'Skip'
    Assert-Equal 'Plan: FAT32 -> Skip' (Get-OptimizationPlan $ssd (New-Vol 'Fixed' 'FAT32') $g0).Action 'Skip'
    Assert-Equal 'Plan: BitLocker locked -> Skip' (Get-OptimizationPlan $ssd (New-Vol 'Fixed' '' 1000 500 'Locked') $g0).Action 'Skip'
    Assert-Equal 'Plan: read-only -> Skip' (Get-OptimizationPlan $ssd (New-Vol 'Fixed' 'NTFS' 1000 500 'Unlocked' $true) $g0).Action 'Skip'
    Assert-Equal 'Plan: global TRIM disabled -> WARN + Skip' "$((Get-OptimizationPlan $ssd (New-Vol 'Fixed' 'NTFS') ([PSCustomObject]@{ Ntfs = 1 })).Level)" 'WARN'
    Assert-Equal 'Plan: USB HDD without switch -> Skip' (Get-OptimizationPlan $uhdd (New-Vol 'Fixed' 'NTFS') $g0).Action 'Skip'
    Assert-Equal 'Plan: USB HDD with -AllowExternalDefrag -> Defrag' (Get-OptimizationPlan $uhdd (New-Vol 'Fixed' 'NTFS') $g0 $true).Action 'Defrag'
    Assert-Equal 'Plan: unclassified disk -> Skip' (Get-OptimizationPlan $null (New-Vol 'Fixed' 'NTFS') $g0).Action 'Skip'
    $tt = Get-TrimGlobalState "NTFS DisableDeleteNotify = 0   (Autorise l’envoi d'opérations TRIM)`r`nReFS DisableDeleteNotify = 1  (x)"
    Assert-True 'TRIM parsing 2-line localized output' ($tt.Ntfs -eq 0 -and $tt.ReFS -eq 1)
    Assert-Equal 'TRIM parsing old 1-line output' (Get-TrimGlobalState 'DisableDeleteNotify = 1').Ntfs 1

    $pfInfo = [PSCustomObject]@{ Warnings = @(); Info = @('TiWorker active: operations may be slower'); FreeGB = 100; TrustedInstaller = 'Manual/Running' }
    $pfWarn = [PSCustomObject]@{ Warnings = @('Restart pending'); Info = @(); FreeGB = 100; TrustedInstaller = 'Manual/Running' }
    Assert-Equal 'Pre-check: TiWorker active is informational (OK)' (Get-PreflightResult $pfInfo).St 'OK'
    Assert-Equal 'Pre-check: restart pending is WARN' (Get-PreflightResult $pfWarn).St 'WARN'

    # ── 7. Score, steps, HTML, JSON ──
    wc ''; wc "    -- SCORE / HTML / JSON $('-' * 53)" DarkGray
    $sc = Get-SanteSummary @([PSCustomObject]@{ St = 'GOOD' }, [PSCustomObject]@{ St = 'MEDIUM' }) @([PSCustomObject]@{ Sec = 'Repair'; St = 'ERROR' }, [PSCustomObject]@{ Sec = 'Health'; St = 'OK' }, [PSCustomObject]@{ Sec = 'Report'; St = 'ERROR' })
    Assert-True 'Score: 100 - 5 (MEDIUM) - 10 (step ERROR) = 85, label MEDIUM' ($sc.Score -eq 85 -and $sc.Label -eq 'MEDIUM')
    $sc2 = Get-SanteSummary @([PSCustomObject]@{ St = 'GOOD' }) @([PSCustomObject]@{ Sec = 'Repair'; St = 'ERROR' })
    Assert-True 'Score: GOOD health + step ERROR is never GOOD' ($sc2.Label -ne 'GOOD')
    Assert-True 'Score: UNKNOWN is never GOOD' ((Get-SanteSummary @() @([PSCustomObject]@{ Sec = 'Repair'; St = 'UNKNOWN' })).Label -ne 'GOOD')
    Assert-Equal 'HTML encoding' (ConvertTo-HtmlText '<b>&"x"</b>') '&lt;b&gt;&amp;&quot;x&quot;&lt;/b&gt;'

    $before = $Script:Results.Count
    Invoke-Step 'SelfTest_NonTerminating' 'Step: non-terminating error' 'SelfTest' { Write-Error 'simulated failure' }
    $last = $Script:Results[$Script:Results.Count - 1]
    Assert-Equal 'Invoke-Step: non-terminating error is reported as ERROR' $last.St 'ERROR'
    Invoke-Step 'SelfTest_Explicit' 'Step: explicit UNKNOWN' 'SelfTest' { New-StepResult 'UNKNOWN' 'x' }
    Assert-Equal 'Invoke-Step: explicit status kept' $Script:Results[$Script:Results.Count - 1].St 'UNKNOWN'
    while ($Script:Results.Count -gt $before) { $Script:Results.RemoveAt($Script:Results.Count - 1) }

    $deep = [ordered]@{ L1 = [ordered]@{ L2 = [ordered]@{ L3 = [ordered]@{ L4 = [ordered]@{ L5 = [ordered]@{ L6 = [ordered]@{ L7 = 'bottom' } } } } } }; One = @('single'); Empty = @(); Accent = 'é <>&' }
    $js = ConvertTo-Json -InputObject $deep -Depth 10
    $back = ConvertFrom-Json -InputObject $js
    Assert-True 'JSON: 7 nested levels survive Depth 10' ($back.L1.L2.L3.L4.L5.L6.L7 -eq 'bottom')
    Assert-True 'JSON: single-element array stays an array' ($js -match '"One":\s*\[')
    Assert-True 'JSON: empty array serialized as []' ($js -match '"Empty":\s*\[\s*\]')
    Assert-True 'JSON: special characters round-trip' ($back.Accent -eq 'é <>&')
    $tmp = Join-Path $Script:Root ('selftest_probe_' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        Write-TextFileAtomic -Path $tmp -Content $js
        $bytes = [System.IO.File]::ReadAllBytes($tmp)
        Assert-True 'JSON file: UTF-8 without BOM' (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF))
        Assert-True 'JSON file: re-read with ConvertFrom-Json' ($null -ne (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($tmp, $Script:Utf8NoBom))))
        Assert-True 'JSON file: no temp file left behind' (-not (Test-Path -LiteralPath "$tmp.tmp"))
    } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
    Update-Sante
    $ro = New-ReportObject -Status 'Completed'
    $roJson = ConvertTo-Json -InputObject $ro -Depth 10
    $roBack = ConvertFrom-Json -InputObject $roJson
    Assert-True 'JSON: report object has the full schema' (($ro.Keys -contains 'SchemaVersion') -and ($ro.Keys -contains 'Health') -and ($ro.Keys -contains 'Results') -and ($ro.Keys -contains 'Disks') -and ($ro.Keys -contains 'Dism') -and ($ro.Keys -contains 'Files') -and $roBack.Script.Version -eq $Script:Version)

    # ── Summary ──
    wc ''
    Write-BoxTop
    Write-BoxLine "  SELFTEST: $($Script:TestPass) passed, $($Script:TestFail) failed, $($Script:TestTotal - $Script:TestPass - $Script:TestFail) skipped (total $($Script:TestTotal))" $(if ($Script:TestFail -eq 0) { 'Green' } else { 'Red' })
    Write-BoxBot
    $stPath = Join-Path $Script:Root "selftest_$($Script:Stamp).json"
    try {
        $o = [ordered]@{ SchemaVersion = $Script:SchemaVersion; Script = 'SpicyCheck'; Version = $Script:Version; Mode = 'SelfTest'; PowerShell = "$($PSVersionTable.PSVersion) $($PSVersionTable.PSEdition)"; Passed = $Script:TestPass; Failed = $Script:TestFail; Total = $Script:TestTotal; Tests = @($Script:TestResults.ToArray()) }
        Write-TextFileAtomic -Path $stPath -Content (ConvertTo-Json -InputObject $o -Depth 6)
        Write-Log "SelfTest JSON: $stPath" 'INFO'
    } catch { Write-Log "SelfTest JSON failed: $($_.Exception.Message)" 'ERROR'; wc "  ! SelfTest JSON could not be written: $($_.Exception.Message)" Red }
    if ($Script:TestFail -gt 0) { return 1 }
    return 0
}

# ════════════════════════════════════════════════════════════════
#  MAIN
# ════════════════════════════════════════════════════════════════
$Script:Root = Resolve-ReportFolder
$Script:LogFile = Join-Path $Script:Root "maintenance_$($Script:Stamp).log"
$Script:DismLog = Join-Path $Script:Root "dism_$($Script:Stamp).log"
$Script:ReportPath = Join-Path $Script:Root "report_$($Script:Stamp).html"
$Script:JsonPath = Join-Path $Script:Root "report_$($Script:Stamp).json"
$Script:Interactive = (-not $Silent) -and [Environment]::UserInteractive -and (-not [Console]::IsInputRedirected)

$exitCode = 0
try {
    Write-Log "SpicyCheck v$($Script:Version) started - PS $($PSVersionTable.PSVersion) $($PSVersionTable.PSEdition) - SelfTest=$SelfTest Silent=$Silent" 'INFO'
    if ($ExportJSON) { Write-Log '-ExportJSON is deprecated and ignored: the JSON report is always written.' 'INFO' }

    if ($SelfTest) {
        $Script:JsonWritten = $true   # no maintenance JSON in SelfTest mode (selftest_<stamp>.json is written instead)
        Write-Banner
        $exitCode = Invoke-SelfTest
    } else {
        $Script:TotalSteps = 2 + $(if (-not $SkipCleanup) { 1 } else { 0 }) + $(if (-not $SkipRepair) { 1 } else { 0 }) + $(if (-not $SkipOptimization) { 1 } else { 0 })
        Write-Banner
        Write-SysInfo
        Write-HealthDiag

        if (-not $SkipCleanup) { Start-Cleanup } else { Add-Result 'Cleanup' 'SKIP' 'Skipped (-SkipCleanup)' 'Cleanup' }
        if (-not $SkipRepair) { Start-Repair } else { Add-Result 'Repair' 'SKIP' 'Skipped (-SkipRepair)' 'Repair' }
        if (-not $SkipOptimization) { Start-Optimization } else { Add-Result 'Optimization' 'SKIP' 'Skipped (-SkipOptimization)' 'Optimization' }

        Write-Section 'REPORT GENERATION' '='
        $Script:EndTime = Get-Date
        Update-Sante
        $Script:ReportStatus.Html.Path = $Script:ReportPath
        try {
            $null = New-HTMLReport -File $Script:ReportPath
            $Script:ReportStatus.Html.Status = 'Written'
            Write-Log "HTML report written: $($Script:ReportPath)" 'OK'
            Write-StepLine 'HTML report' $Script:ReportPath 'OK'
        } catch {
            $Script:ReportStatus.Html.Status = 'Failed'; $Script:ReportStatus.Html.Error = $_.Exception.Message
            Write-Log "HTML report FAILED: $($_.Exception.Message)" 'ERROR'
            Write-StepLine 'HTML report' "ERROR: $($_.Exception.Message)" 'ERROR'
        }
        $finalStatus = Get-FinalStatus
        if (Write-JsonReport -Status $finalStatus) { Write-StepLine 'JSON report' $Script:JsonPath 'OK' } else { Write-StepLine 'JSON report' "ERROR: $($Script:ReportStatus.Json.Error)" 'ERROR' }
        $finalStatus = Get-FinalStatus   # a failed JSON write is reflected below
        if ($Script:ReportStatus.Json.Status -eq 'Failed' -and $finalStatus -eq 'Completed') { $finalStatus = 'CompletedWithErrors' }

        Write-Summary -Status $finalStatus
        $c = Get-ResultCounts
        if ($c.Error -gt 0 -or $Script:ReportStatus.Html.Status -eq 'Failed' -or $Script:ReportStatus.Json.Status -eq 'Failed') { $exitCode = 1 }

        if ($Script:Interactive -and $Script:ReportStatus.Html.Status -eq 'Written') {
            wc ''
            $open = Read-Host '  Open the HTML report now? (Y/N)'
            if ($open -match '^(y|o)') { Start-Process -FilePath $Script:ReportPath }
        }
    }
} catch {
    $Script:Fatal = $_
    $exitCode = 2
    Write-Log "FATAL: $($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)" 'ERROR'
    wc "  FATAL ERROR: $($_.Exception.Message)" Red
    try {
        $msg = "SpicyCheck v$($Script:Version) fatal error - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')`r`n$($_.Exception.Message)`r`n$($_.InvocationInfo.PositionMessage)"
        [System.IO.File]::WriteAllText($Script:ErrFile, $msg, $Script:Utf8NoBom)
    } catch { Write-Log "Could not write $($Script:ErrFile): $($_.Exception.Message)" 'WARN' }
} finally {
    # Guarantee: a JSON report exists, even after a fatal error or Ctrl+C (partial, Status = 'Aborted').
    if (-not $Script:JsonWritten -and -not $SelfTest) {
        if ($null -eq $Script:EndTime) { $Script:EndTime = Get-Date }
        Update-Sante
        $null = Write-JsonReport -Status 'Aborted'
        if ($Script:ReportStatus.Json.Status -eq 'Written') { wc "  Partial JSON report: $($Script:JsonPath)" Yellow }
    }
    $global:ProgressPreference = $Script:SavedProgressPreference
}
if ($Script:Interactive) { $null = Read-Host '  Press ENTER to close' }
exit $exitCode

# SIG # Begin signature block
# MIIFwgYJKoZIhvcNAQcCoIIFszCCBa8CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCD+f2x1yEzyoAwT
# 64UpHN8sMMd87dAyk5A7ud1z78IWC6CCAygwggMkMIICDKADAgECAhB6X4r8AlBU
# p0MV3JpMuQ6sMA0GCSqGSIb3DQEBCwUAMCoxKDAmBgNVBAMMH05lcGhyZW4gUG93
# ZXJTaGVsbCBDb2RlIFNpZ25pbmcwHhcNMjYwNzA0MDIzMzIwWhcNMzEwNzA0MDI0
# MzIwWjAqMSgwJgYDVQQDDB9OZXBocmVuIFBvd2VyU2hlbGwgQ29kZSBTaWduaW5n
# MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA1JnV5AocUnAMNIG3nYF9
# 5mOQz5NzMYJqc9D6mq3pjRlmuYIgvYEuJL5dvt8eoAiUKd+XHTaY5wl+zt7LUon+
# TmEldVwfrYvROpI+5TDyBRc5BzY4uACsA4JUM4ienjX04BBKT3uH6JwHzBluWqcG
# Xrg16NqzDiae7WNzVrev+BME00mgSvBo3hKp3sHIvFQaAmjGXLyJd+llfnBpmoD9
# JnOxMKO7VFIlhAz5cEUnFu/xDLHgARdBUfXA5odScWKiDvygNZsH1vHo07Oo7pDK
# awR3bT6lcXWRXSUmawgE1mZra+b9qpeNol+5J+86zN83RccBKZBUtQQoyy+cv20x
# VQIDAQABo0YwRDAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwMw
# HQYDVR0OBBYEFNxVaDYoNv8UXQWnbtEy/DTaQHjYMA0GCSqGSIb3DQEBCwUAA4IB
# AQCE4NqZbeximmbNEORyLxvIYiMQwP59B9R95blQQ/zugPSt4wab61yBbgO1E3mH
# mUdN0fCHhN/u0uB7h7ZBYw1w4hnzoiBac4UYzsXH4/D41gBjutbtDllRy6/zs3dl
# /hbbHAmwKXdjNVLG9cPkpWlkvKR1DJLMugU2uj+S6k+U7DfHo76sbAKqiu3biXtd
# mao6PP99EU7JBYZjsJ+BsnYcZ2KcnZ8TKiRuhSXoxAyPman7Z0BVo1H2O+fxd96b
# 4W8VclmpFh7T2CyRAHolwEy5coFYyueisO0PZg+nKwXr66+m1T1CBLQYwh79/SKO
# wGUJyU5RtTryD+hfLwkTQKVCMYIB8DCCAewCAQEwPjAqMSgwJgYDVQQDDB9OZXBo
# cmVuIFBvd2VyU2hlbGwgQ29kZSBTaWduaW5nAhB6X4r8AlBUp0MV3JpMuQ6sMA0G
# CWCGSAFlAwQCAQUAoIGEMBgGCisGAQQBgjcCAQwxCjAIoAKAAKECgAAwGQYJKoZI
# hvcNAQkDMQwGCisGAQQBgjcCAQQwHAYKKwYBBAGCNwIBCzEOMAwGCisGAQQBgjcC
# ARUwLwYJKoZIhvcNAQkEMSIEICND3xdFJEuLYGmWLPGL0sa8IEIN7wTYNMWy5qsi
# RujzMA0GCSqGSIb3DQEBAQUABIIBAJqw6XESzlFDUvzCW7qR3MQ5r9frxXYLica5
# S8h9TLx34ZeeB4CLRWO69BwDh1fc3GYQ0vE9GtkTVf9LTp/pA+4yln7tTF/ONNus
# HK2v0OXmbzj0+WJ8zzuh1aJZ6W5Bc0TK8AuXOL/bAixjP96P85uc8bwxjhDqSWQm
# 0UTeJ/5TG5lWX1Gz6ZqDRSmge9mA45OBq1A9+nGNBHBodQbXMCqqDfkweoiPBZCE
# YipEcUrxCxDIT9aTTlCh0WJw4ZrBIsJIQ5k0cRGNKvNF1wGSztXtPyMN9QOg743u
# ZBc+2JNGh7eUX+TvYh4JDnE2nVPptdXHkxZkjmW9d0ED7N749zc=
# SIG # End signature block
