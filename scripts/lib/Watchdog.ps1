#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-SystemBootTimeUtc {
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $os) {
            $bt = Get-Prop $os 'LastBootUpTime' $null
            if ($null -ne $bt) { return ([DateTime]$bt).ToUniversalTime() }
        }
    } catch {}
    return [DateTime]::UtcNow.AddMilliseconds(-[Environment]::TickCount64)
}

function Get-MaxDieTempC {
    param($TelemetryLatest)
    if ($null -eq $TelemetryLatest) { return $null }
    $vals = [System.Collections.Generic.List[double]]::new()
    foreach ($prop in @('tctlC', 'ccd0TempC', 'ccd1TempC')) {
        $v = Get-Prop $TelemetryLatest $prop
        if ($null -ne $v) {
            $d = [double]$v
            if ($d -gt 0.0 -and $d -lt 150.0) { $vals.Add($d) }
        }
    }
    if ($vals.Count -eq 0) { return $null }
    return [double](($vals | Measure-Object -Maximum).Maximum)
}

function Convert-ApicIdToLogicalCore {
    param(
        [int]$ApicId,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null
    )
    if ($ApicId -lt 0) { return -1 }

    # Prefer exact hardware x2APIC -> logical core map from SmuCtl info (essential for Dual-CCD Ryzen where CCD1 APIC jumps to 16+)
    if ($null -ne $ApicToCoreMap) {
        $keyStr = "$ApicId"
        if ($ApicToCoreMap.Contains($keyStr) -and $null -ne $ApicToCoreMap[$keyStr]) {
            return [int]$ApicToCoreMap[$keyStr]
        }
        if ($ApicToCoreMap.Contains($ApicId) -and $null -ne $ApicToCoreMap[$ApicId]) {
            return [int]$ApicToCoreMap[$ApicId]
        }
    }

    # Fallback heuristic for sequential single-CCD APIC IDs when hardware map is unavailable
    $core = [int][Math]::Floor($ApicId / [Math]::Max(1, $ThreadsPerCore))
    if ($core -ge 0 -and $core -lt $PhysicalCores) {
        return $core
    }
    return -1
}

function ConvertFrom-WheaEventXml {
    param(
        [AllowEmptyString()][AllowNull()][string]$XmlText = '',
        [AllowEmptyString()][AllowNull()][string]$FallbackMessage = ''
    )
    $apicId = -1
    $errorType = ''
    $errorSource = ''

    if (-not [string]::IsNullOrWhiteSpace($XmlText)) {
        try {
            $xml = [System.Xml.XmlDocument]::new()
            $xml.LoadXml($XmlText)
            $dataNodes = $xml.SelectNodes('//*[local-name()="Data"]')
            if ($null -ne $dataNodes) {
                foreach ($node in $dataNodes) {
                    if ($null -eq $node -or (-not ($node -is [System.Xml.XmlElement]))) { continue }
                    $attrName = [string]$node.GetAttribute('Name')
                    if ([string]::IsNullOrWhiteSpace($attrName)) { continue }
                    $textVal = ([string]$node.InnerText).Trim()
                    switch ($attrName) {
                        'ApicId'      { if ($textVal -match '^\d+$') { $apicId = [int]$textVal } }
                        'ErrorType'   { $errorType = $textVal }
                        'ErrorSource' { $errorSource = $textVal }
                    }
                }
            }
        }
        catch {
            # Malformed XML falls through cleanly to message regex fallback below
        }
    }

    if ($apicId -lt 0 -and (-not [string]::IsNullOrWhiteSpace($FallbackMessage))) {
        if ($FallbackMessage -match 'APIC[\s\-]*ID\s*[:=]\s*(\d+)') {
            $apicId = [int]$Matches[1]
        }
    }

    return [PSCustomObject]@{
        ApicId      = $apicId
        ErrorType   = $errorType
        ErrorSource = $errorSource
    }
}

function Get-WheaEventsSince {
    param(
        [Parameter(Mandatory)][DateTime]$SinceUtc,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null
    )
    $results = [System.Collections.Generic.List[object]]::new()
    try {
        $filter = @{
            LogName      = 'System'
            ProviderName = 'Microsoft-Windows-WHEA-Logger'
            StartTime    = $SinceUtc.ToLocalTime()
        }
        $events = @(Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })
        foreach ($ev in $events) {
            if ($ev.Id -notin @(18, 19, 20, 46, 47)) { continue }
            $rawMsg = ''
            try {
                $mVal = Get-Prop $ev 'Message' $null
                if ($null -ne $mVal) { $rawMsg = [string]$mVal }
            } catch {}
            $xmlRaw = ''
            try { $xmlRaw = [string]$ev.ToXml() } catch {}
            $parsed = ConvertFrom-WheaEventXml -XmlText $xmlRaw -FallbackMessage $rawMsg
            $coreIdx = Convert-ApicIdToLogicalCore -ApicId $parsed.ApicId `
                -ThreadsPerCore $ThreadsPerCore -PhysicalCores $PhysicalCores -ApicToCoreMap $ApicToCoreMap
            $tc = Get-Prop $ev 'TimeCreated' $null
            $timeUtcStr = if ($null -ne $tc) { ([DateTime]$tc).ToUniversalTime().ToString('O') } else { [DateTime]::UtcNow.ToString('O') }
            $results.Add([PSCustomObject]@{
                TimeUtc     = $timeUtcStr
                EventId     = [int]$ev.Id
                ApicId      = $parsed.ApicId
                LogicalCore = $coreIdx
                ErrorType   = $parsed.ErrorType
                ErrorSource = $parsed.ErrorSource
                Message     = ($rawMsg -replace '\r?\n', ' ').Trim()
            })
        }
    }
    catch {
        # No matching WHEA events throws an exception in Get-WinEvent on some builds; safe to ignore
    }
    return $results.ToArray()
}

function Get-CrashForensicsSince {
    param(
        [Parameter(Mandatory)][DateTime]$SinceUtc,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null
    )
    $whea = @(Get-WheaEventsSince -SinceUtc $SinceUtc -ThreadsPerCore $ThreadsPerCore `
        -PhysicalCores $PhysicalCores -ApicToCoreMap $ApicToCoreMap | Where-Object { $null -ne $_ -and ($null -ne (Get-Prop $_ 'LogicalCore' $null)) })
    $bugchecks = [System.Collections.Generic.List[object]]::new()
    $unexpectedShutdowns = [System.Collections.Generic.List[object]]::new()
    $userCleanRestarts = [System.Collections.Generic.List[object]]::new()

    try {
        $sysEvents = @(Get-WinEvent -FilterHashtable @{
            LogName   = 'System'
            Id        = @(41, 6008, 1001, 1074)
            StartTime = $SinceUtc.ToLocalTime()
        } -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })

        foreach ($ev in $sysEvents) {
            $rawMsg = ''
            try {
                $mVal = Get-Prop $ev 'Message' $null
                if ($null -ne $mVal) { $rawMsg = [string]$mVal }
            } catch {}
            $tc = Get-Prop $ev 'TimeCreated' $null
            $timeUtcStr = if ($null -ne $tc) { ([DateTime]$tc).ToUniversalTime().ToString('O') } else { [DateTime]::UtcNow.ToString('O') }
            $provName = [string](Get-Prop $ev 'ProviderName' '')
            $summary = [PSCustomObject]@{
                TimeUtc  = $timeUtcStr
                EventId  = [int]$ev.Id
                Provider = $provName
                Message  = ($rawMsg -replace '\r?\n', ' ').Trim()
            }
            if ($ev.Id -eq 1001 -and $provName -match 'BugCheck|WER') {
                $bugchecks.Add($summary)
            }
            elseif (($ev.Id -eq 41 -and $provName -eq 'Microsoft-Windows-Kernel-Power') -or ($ev.Id -eq 6008 -and $provName -eq 'EventLog')) {
                $unexpectedShutdowns.Add($summary)
            }
            elseif ($ev.Id -eq 1074 -and $provName -match 'User32') {
                $userCleanRestarts.Add($summary)
            }
        }
    }
    catch { <# no events #> }

    $attributedCore = -1
    $wheaWithCore = $whea | Where-Object { $_.LogicalCore -ge 0 } | Select-Object -First 1
    if ($null -ne $wheaWithCore) {
        $attributedCore = $wheaWithCore.LogicalCore
    }

    return [PSCustomObject]@{
        WheaEvents          = @($whea)
        BugChecks           = $bugchecks.ToArray()
        UnexpectedShutdowns = $unexpectedShutdowns.ToArray()
        UserCleanRestarts   = $userCleanRestarts.ToArray()
        AttributedCore      = $attributedCore
        HasWhea             = (@($whea).Count -gt 0)
        HasCrashEvidence    = (@($whea).Count -gt 0 -or $bugchecks.Count -gt 0 -or $unexpectedShutdowns.Count -gt 0)
        HasUserCleanRestart = ($userCleanRestarts.Count -gt 0)
    }
}

$script:Session0DesktopGuardEnabled = $false

function Set-Session0DesktopGuard {
    param([bool]$Enabled)
    $script:Session0DesktopGuardEnabled = $Enabled
}

function Test-WindowsAutoAdminLogonEnabled {
    param([Nullable[bool]]$MockAutoAdminLogon = $null)
    if ($null -ne $MockAutoAdminLogon) { return [bool]$MockAutoAdminLogon }
    try {
        $wl = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -ErrorAction SilentlyContinue
        if ($null -ne $wl) {
            $auto = ([string](Get-Prop $wl 'AutoAdminLogon' '')).Trim()
            $defUser = ([string](Get-Prop $wl 'DefaultUserName' '')).Trim()
            return ($auto -eq '1' -and (-not [string]::IsNullOrWhiteSpace($defUser)))
        }
    } catch {}
    return $false
}

function Get-InteractiveSessionState {
    param(
        $MockSessionState = $null,
        [int]$LogonBurstGraceSec = 45
    )
    if ($null -ne $MockSessionState) {
        return $MockSessionState
    }

    $cid = -1
    $userName = ''
    $connectState = -1
    $sessionFlags = -1
    $logonUiRunning = $false
    $userInitRunning = $false
    $explorerAgeSec = -1.0

    try {
        if (-not ('Undervolty.WtsSessionProbe' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace Undervolty {
    public static class WtsSessionProbe {
        [DllImport("kernel32.dll")]
        private static extern uint WTSGetActiveConsoleSessionId();

        [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool WTSQuerySessionInformation(
            IntPtr hServer, int sessionId, int wtsInfoClass, out IntPtr ppBuffer, out int pBytesReturned);

        [DllImport("wtsapi32.dll")]
        private static extern void WTSFreeMemory(IntPtr pMemory);

        public static void QueryConsoleSession(out int consoleSessionId, out string userName, out int connectState, out int sessionFlags) {
            consoleSessionId = -1;
            userName = "";
            connectState = -1;
            sessionFlags = -1;
            uint rawCid = WTSGetActiveConsoleSessionId();
            if (rawCid == 0xFFFFFFFFu) return;
            consoleSessionId = unchecked((int)rawCid);

            IntPtr buf;
            int bytes;
            if (WTSQuerySessionInformation(IntPtr.Zero, consoleSessionId, 5, out buf, out bytes)) {
                try { userName = Marshal.PtrToStringUni(buf) ?? ""; }
                finally { WTSFreeMemory(buf); }
            }
            if (WTSQuerySessionInformation(IntPtr.Zero, consoleSessionId, 8, out buf, out bytes)) {
                try { if (bytes >= 4) connectState = Marshal.ReadInt32(buf, 0); }
                finally { WTSFreeMemory(buf); }
            }
            if (WTSQuerySessionInformation(IntPtr.Zero, consoleSessionId, 25, out buf, out bytes)) {
                try {
                    // On x64 Windows, WTSINFOEXW has 4-byte padding after DWORD Level before WTSINFOEX_LEVEL1_W
                    // (which contains 8-byte aligned LARGE_INTEGER fields):
                    //   offset 0: Level (1), offset 8: SessionId, offset 12: SessionState, offset 16: SessionFlags
                    // On x86: offset 0: Level (1), offset 4: SessionId, offset 8: SessionState, offset 12: SessionFlags
                    int baseOff = (IntPtr.Size == 8) ? 8 : 4;
                    if (bytes >= baseOff + 12 && Marshal.ReadInt32(buf, 0) == 1) {
                        int exSid = Marshal.ReadInt32(buf, baseOff);
                        if (exSid == consoleSessionId) {
                            connectState = Marshal.ReadInt32(buf, baseOff + 4);
                            sessionFlags = Marshal.ReadInt32(buf, baseOff + 8);
                        }
                    }
                }
                finally { WTSFreeMemory(buf); }
            }
        }
    }
}
"@ -ErrorAction Stop
        }
        [Undervolty.WtsSessionProbe]::QueryConsoleSession([ref]$cid, [ref]$userName, [ref]$connectState, [ref]$sessionFlags)
    } catch {}

    try {
        $logonProcs = @(Get-Process -Name 'LogonUI' -ErrorAction SilentlyContinue)
        $logonUiRunning = ($logonProcs.Count -gt 0)
    } catch {}

    try {
        $uiProcs = @(Get-Process -Name 'userinit' -ErrorAction SilentlyContinue)
        $userInitRunning = ($uiProcs.Count -gt 0)
    } catch {}

    try {
        $expProcs = @(Get-Process -Name 'explorer' -ErrorAction SilentlyContinue)
        foreach ($ep in $expProcs) {
            try {
                if ($cid -lt 0 -or $ep.SessionId -eq $cid) {
                    $age = ([DateTime]::UtcNow - $ep.StartTime.ToUniversalTime()).TotalSeconds
                    if ($age -ge 0 -and ($explorerAgeSec -lt 0 -or $age -lt $explorerAgeSec)) {
                        $explorerAgeSec = $age
                    }
                }
            } catch {}
        }
    } catch {}

    $hasUser = (-not [string]::IsNullOrWhiteSpace($userName))
    $isLogonTransition = $userInitRunning -or ($hasUser -and $explorerAgeSec -ge 0 -and $explorerAgeSec -lt $LogonBurstGraceSec)
    # WTS_SESSIONSTATE_LOCK = 0, WTS_SESSIONSTATE_UNLOCK = 1 on Windows 8/10/11
    $isUnlockedDesktop = $false
    if ($hasUser -and $connectState -eq 0) {
        if ($sessionFlags -eq 1) {
            $isUnlockedDesktop = $true
        }
        elseif ($sessionFlags -lt 0 -and (-not $logonUiRunning) -and $explorerAgeSec -ge 0) {
            $isUnlockedDesktop = $true
        }
    }
    $isLocked = (-not $isUnlockedDesktop) -and ((-not $hasUser) -or ($sessionFlags -eq 0) -or $logonUiRunning)

    return [PSCustomObject]@{
        ActiveConsoleSessionId = $cid
        UserName               = $userName
        ConnectState           = $connectState
        SessionFlags           = $sessionFlags
        IsLocked               = $isLocked
        IsUnlockedDesktop      = $isUnlockedDesktop
        IsLogonTransition      = $isLogonTransition
        ExplorerAgeSec         = [Math]::Round($explorerAgeSec, 1)
        UserInitRunning        = $userInitRunning
        LogonUiRunning         = $logonUiRunning
    }
}

function Get-Session0DesktopYieldDecision {
    param(
        [Nullable[bool]]$GuardEnabledOverride = $null,
        $MockSessionState = $null,
        [Nullable[bool]]$MockAutoAdminLogon = $null
    )
    $enabled = if ($null -ne $GuardEnabledOverride) { [bool]$GuardEnabledOverride } else { [bool]$script:Session0DesktopGuardEnabled }
    if (-not $enabled) {
        return [PSCustomObject]@{
            ShouldYield       = $false
            WaitForLogonBurst = $false
            AutoLogon         = $false
            Reason            = ''
            SessionState      = $null
        }
    }

    $sess = Get-InteractiveSessionState -MockSessionState $MockSessionState
    $autoLogon = Test-WindowsAutoAdminLogonEnabled -MockAutoAdminLogon $MockAutoAdminLogon

    if ($sess.IsLogonTransition) {
        if ($autoLogon) {
            return [PSCustomObject]@{
                ShouldYield       = $false
                WaitForLogonBurst = $true
                AutoLogon         = $true
                Reason            = "Windows AutoLogon profile-load transition in progress (userinit=$($sess.UserInitRunning), explorerAge=$($sess.ExplorerAgeSec)s); waiting cleanly at CO=0."
                SessionState      = $sess
            }
        }
        # Windows 10/11 ARSO (Automatic Restart Sign-On) pre-loads userinit/explorer BEHIND a locked screen
        # (SessionFlags == 0 and LogonUI still active, IsUnlockedDesktop == false). Wait cleanly at CO=0 instead
        # of permanently pausing an unattended overnight run — if a real user finishes unlocking, SessionFlags
        # flips to 1 (or LogonUI exits) within ~1s and immediately triggers ShouldYield!
        if (($sess.SessionFlags -eq 0) -and $sess.LogonUiRunning -and (-not $sess.IsUnlockedDesktop)) {
            return [PSCustomObject]@{
                ShouldYield       = $false
                WaitForLogonBurst = $true
                AutoLogon         = $false
                Reason            = "Locked-screen logon/ARSO transition in progress (user='$($sess.UserName)', userinit=$($sess.UserInitRunning), explorerAge=$($sess.ExplorerAgeSec)s); holding safely at CO=0."
                SessionState      = $sess
            }
        }
        return [PSCustomObject]@{
            ShouldYield       = $true
            WaitForLogonBurst = $false
            AutoLogon         = $false
            Reason            = "Active Windows user logon transition detected (user='$($sess.UserName)', userinit=$($sess.UserInitRunning), explorerAge=$($sess.ExplorerAgeSec)s) — yielding at CO=0 to prevent mid-login crash."
            SessionState      = $sess
        }
    }

    if ($sess.IsUnlockedDesktop -and (-not $autoLogon)) {
        return [PSCustomObject]@{
            ShouldYield       = $true
            WaitForLogonBurst = $false
            AutoLogon         = $false
            Reason            = "Unlocked interactive desktop detected (user='$($sess.UserName)', session=$($sess.ActiveConsoleSessionId)) — auto-pausing Session 0 stress testing at CO=0."
            SessionState      = $sess
        }
    }

    return [PSCustomObject]@{
        ShouldYield       = $false
        WaitForLogonBurst = $false
        AutoLogon         = $autoLogon
        Reason            = ''
        SessionState      = $sess
    }
}

function Stop-ProcessTreeSafe {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) {
            $Process.Kill($true)
            $Process.WaitForExit(5000) | Out-Null
        }
    }
    catch {
        try { Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
}

function Wait-StressProcessWithWatchdog {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
        [Parameter(Mandatory)][int]$DurationSec,
        [Parameter(Mandatory)][DateTime]$StartUtc,
        [string]$Phase = '',
        [string]$TestName = '',
        [int[]]$TargetCores = @(),
        [string]$CoMapStr = '',
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null,
        [Nullable[double]]$EffectiveMaxTempC = $null,
        [scriptblock]$LiveErrorCheck = $null,
        [switch]$ExpectNaturalExit,
        [scriptblock]$BeforeProcessTerminate = $null
    )
    $pollSec = [Math]::Max(2, [int]$Config.Safety.watchdogPollIntervalSec)
    $maxTempC = if ($null -ne $EffectiveMaxTempC -and $EffectiveMaxTempC -gt 0) {
        [double]$EffectiveMaxTempC
    } else {
        [double]$Config.Safety.maxTempC
    }
    $pptStepEnabled = [bool](Get-Prop $Config.Safety 'enableThermalPptStepDown' $false)
    $emergMargin = [double](Get-Prop $Config.Safety 'emergencyThermalAbortMarginC' 4.0)
    $abortTempC = if ($pptStepEnabled -or $Phase -eq 'Phase0_Baseline' -or $Phase -eq 'Phase1_PboEnvelope') {
        $maxTempC
    } else {
        $maxTempC + [Math]::Max(1.5, $emergMargin)
    }
    $maxHotPolls = [int]$Config.Safety.maxTempConsecutivePolls
    $hotPolls = 0

    $peakTemp = 0.0
    $tempSum = 0.0
    $tempSamples = 0
    $reportedSum = 0.0
    $effectiveSum = 0.0
    $stretchMin = 1.0
    $clockSamples = 0
    $vcoreSum = 0.0
    $vcoreSamples = 0

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastHbRefreshUtc = [DateTime]::MinValue
    $stopSentinel = Join-Path $Config.Paths.StateDir 'stop.requested'
    $status = 'PASS'
    $reason = ''
    $wheaHit = @()
    $offendingCore = if ($TargetCores.Count -eq 1) { $TargetCores[0] } else { -1 }
    $exitedInLoop = $false
    $postExitLiveCheckDone = $false
    $beforeTermInvoked = $false
    $stopWithSoftLanding = {
        if (-not $beforeTermInvoked -and $null -ne $BeforeProcessTerminate) {
            $beforeTermInvoked = $true
            try { & $BeforeProcessTerminate } catch {}
        }
        Stop-ProcessTreeSafe -Process $Process
    }

    while ($true) {
        if (Test-Path $stopSentinel) {
            $status = 'USER_STOP'
            $reason = 'Graceful stop requested via stop.requested sentinel.'
            & $stopWithSoftLanding
            break
        }

        if ($script:Session0DesktopGuardEnabled) {
            $yieldCheck = Get-Session0DesktopYieldDecision
            if ($yieldCheck.ShouldYield -or ($yieldCheck.WaitForLogonBurst -and (-not $yieldCheck.AutoLogon))) {
                $status = 'DESKTOP_YIELD'
                $reason = $yieldCheck.Reason
                & $stopWithSoftLanding
                break
            }
        }

        if ($Process.HasExited) {
            $exitedInLoop = $true
            Start-Sleep -Milliseconds 250
            if ($LiveErrorCheck) {
                $postExitLiveCheckDone = $true
                $errMsg = & $LiveErrorCheck
                if (-not [string]::IsNullOrWhiteSpace([string]$errMsg)) {
                    $status = 'CALC_ERROR'
                    $reason = ([string]$errMsg).Trim()
                    break
                }
            }
            if ($ExpectNaturalExit) {
                if ($Process.ExitCode -ne 0) {
                    $status = 'CALC_ERROR'
                    $reason = "Stress process exited prematurely with code $($Process.ExitCode)."
                }
                break
            }
            else {
                # Process wasn't supposed to exit before DurationSec
                if ($sw.Elapsed.TotalSeconds -lt ($DurationSec - 5) -or $Process.ExitCode -ne 0) {
                    $status = 'CALC_ERROR'
                    $reason = "Stress process exited unexpectedly at $([Math]::Round($sw.Elapsed.TotalSeconds,1))s with code $($Process.ExitCode)."
                }
                break
            }
        }

        if ($sw.Elapsed.TotalSeconds -ge $DurationSec) {
            break
        }

        # 1. Check live calculation error callback (Prime95 results.txt / y-cruncher log)
        if ($LiveErrorCheck) {
            $errMsg = & $LiveErrorCheck
            if (-not [string]::IsNullOrWhiteSpace([string]$errMsg)) {
                $status = 'CALC_ERROR'
                $reason = ([string]$errMsg).Trim()
                & $stopWithSoftLanding
                break
            }
        }

        # 2. Check WHEA-Logger events (Event ID 18/19/20/46/47) using exact hardware x2APIC map
        $whea = @(Get-WheaEventsSince -SinceUtc $StartUtc -ThreadsPerCore $ThreadsPerCore `
            -PhysicalCores $PhysicalCores -ApicToCoreMap $ApicToCoreMap | Where-Object { $null -ne $_ -and ($null -ne (Get-Prop $_ 'LogicalCore' $null)) })
        if ($whea.Count -gt 0) {
            $status = 'WHEA_ERROR'
            $wheaHit = $whea
            if ($whea[0].LogicalCore -ge 0) { $offendingCore = $whea[0].LogicalCore }
            $reason = "WHEA Event ID $($whea[0].EventId) (APIC=$($whea[0].ApicId), Core=$offendingCore): $($whea[0].Message)"
            & $stopWithSoftLanding
            break
        }

        # 3. Poll SMU telemetry for thermal guardrail (max of Tctl, CCD0, CCD1) + effective clock / stretch tracking
        try {
            $tel = Get-SmuTelemetry -Config $Config -IntervalMs 250
            $lat = if ($null -ne $tel -and (Get-Prop $tel 'ok' $false)) { Get-Prop $tel 'latest' } else { $null }
            if ($null -ne $lat) {
                $tVal = Get-MaxDieTempC -TelemetryLatest $lat
                if ($null -ne $tVal) {
                    $t = [double]$tVal
                    $tempSum += $t
                    $tempSamples++
                    if ($t -gt $peakTemp) { $peakTemp = $t }

                    if ($t -ge $abortTempC) {
                        $hotPolls++
                        if ($hotPolls -ge $maxHotPolls) {
                            $status = 'THERMAL_LIMIT'
                            $tctlRaw = Get-Prop $lat 'tctlC'
                            $ccd0Raw = Get-Prop $lat 'ccd0TempC'
                            $ccd1Raw = Get-Prop $lat 'ccd1TempC'
                            $sensorDetail = "Tctl=$(if ($null -ne $tctlRaw) { [Math]::Round([double]$tctlRaw,1) } else { 'n/a' })C"
                            if ($null -ne $ccd0Raw) { $sensorDetail += ", CCD0=$([Math]::Round([double]$ccd0Raw,1))C" }
                            if ($null -ne $ccd1Raw) { $sensorDetail += ", CCD1=$([Math]::Round([double]$ccd1Raw,1))C" }
                            $reason = "Die temperature reached $([Math]::Round($t,1))C ($sensorDetail >= abort cap ${abortTempC}C; Tctl limit ${maxTempC}C) for $hotPolls consecutive polls."
                            & $stopWithSoftLanding
                            break
                        }
                    }
                    else {
                        $hotPolls = 0
                    }
                }

                $vVal = Get-Prop $lat 'vcoreVidApproxV'
                if ($null -ne $vVal) {
                    $vcoreSum += [double]$vVal
                    $vcoreSamples++
                }

                # Average active clocks over target cores (or all cores if multi-core)
                $allCoreRows = @(Get-Prop $lat 'cores' @())
                $selectedCores = if ($TargetCores.Count -gt 0) {
                    @($allCoreRows | Where-Object { $TargetCores -contains [int](Get-Prop $_ 'logicalCore' -1) })
                } else {
                    $allCoreRows
                }
                if ($selectedCores.Count -gt 0) {
                    $repVals = @($selectedCores | ForEach-Object { Get-Prop $_ 'reportedClockMhz' } | Where-Object { $null -ne $_ })
                    $rep = if ($repVals.Count -gt 0) { [double]($repVals | Measure-Object -Average).Average } else { 0.0 }
                    $effVals = @($selectedCores | ForEach-Object { Get-Prop $_ 'activeClockMhz' } | Where-Object { $null -ne $_ })
                    $eff = if ($effVals.Count -gt 0) { [double]($effVals | Measure-Object -Average).Average } else { $rep }
                    $srVals = @($selectedCores | ForEach-Object { Get-Prop $_ 'stretchRatio' } | Where-Object { $null -ne $_ })
                    $sr = if ($srVals.Count -gt 0) { [double]($srVals | Measure-Object -Minimum).Minimum } else { 1.0 }

                    $reportedSum += $rep
                    $effectiveSum += $eff
                    $clockSamples++
                    if ($sr -lt $stretchMin) { $stretchMin = $sr }

                    Write-TelemetryRow -Config $Config -Phase $Phase -TestName $TestName `
                        -TargetCore ($TargetCores -join ';') -CoMapStr $CoMapStr `
                        -TctlC ([double]($tVal ?? 0.0)) -ReportedMhz $rep -EffectiveMhz $eff `
                        -StretchRatio $sr -VcoreV ([double]($vVal ?? 0.0))
                }
            }
        }
        catch {
            # Telemetry read failures must never crash the stress watchdog loop
        }

        if ((-not (Test-SmuSimulationActive)) -and (([DateTime]::UtcNow - $lastHbRefreshUtc).TotalSeconds -ge 15) -and (Get-Command Set-ActiveRunHeartbeat -ErrorAction SilentlyContinue)) {
            try {
                $hbStage = if ($TestName) { "$Phase - $TestName" } else { $Phase }
                Set-ActiveRunHeartbeat -Config $Config -ProfileName ([string](Get-Prop $Config 'ProfileName' '')) -Stage $hbStage
                $lastHbRefreshUtc = [DateTime]::UtcNow
            } catch {}
        }

        $remainingMs = [int](($DurationSec - $sw.Elapsed.TotalSeconds) * 1000)
        $sleepMs = [Math]::Min($pollSec * 1000, [Math]::Max(200, $remainingMs))
        $sleptMs = 0
        $earlyBreak = $false
        while ($sleptMs -lt $sleepMs) {
            $sliceMs = [Math]::Min(500, $sleepMs - $sleptMs)
            Start-Sleep -Milliseconds $sliceMs
            $sleptMs += $sliceMs
            if (Test-Path $stopSentinel) {
                $status = 'USER_STOP'
                $reason = 'Graceful stop requested via stop.requested sentinel.'
                & $stopWithSoftLanding
                $earlyBreak = $true
                break
            }
            if ($script:Session0DesktopGuardEnabled) {
                $yieldSlice = Get-Session0DesktopYieldDecision
                if ($yieldSlice.ShouldYield -or ($yieldSlice.WaitForLogonBurst -and (-not $yieldSlice.AutoLogon))) {
                    $status = 'DESKTOP_YIELD'
                    $reason = $yieldSlice.Reason
                    & $stopWithSoftLanding
                    $earlyBreak = $true
                    break
                }
            }
            if ($Process.HasExited -or $sw.Elapsed.TotalSeconds -ge $DurationSec) {
                break
            }
        }
        if ($earlyBreak) { break }
    }

    # Ensure process is stopped when duration completes (invoking soft-landing FMax clamp beforehand if provided)
    $stoppedPostLoop = $false
    if (-not $Process.HasExited) {
        $stoppedPostLoop = $true
        & $stopWithSoftLanding
    }
    $sw.Stop()

    # Final post-stop calculation error check (catches late-window errors flushed between last poll and soft-landing stop)
    if ($status -eq 'PASS' -and $null -ne $LiveErrorCheck -and (-not $postExitLiveCheckDone)) {
        Start-Sleep -Milliseconds 150
        $errMsg = & $LiveErrorCheck
        if (-not [string]::IsNullOrWhiteSpace([string]$errMsg)) {
            $status = 'CALC_ERROR'
            $reason = ([string]$errMsg).Trim()
        }
    }

    # Catch a silent non-zero exit if the process died on its own between the last loop check and post-loop stop
    if ($status -eq 'PASS' -and (-not $stoppedPostLoop) -and (-not $exitedInLoop) -and $Process.HasExited) {
        try {
            if ($Process.ExitCode -ne 0) {
                $status = 'CALC_ERROR'
                $reason = "Stress process exited unexpectedly at $([Math]::Round($sw.Elapsed.TotalSeconds,1))s with code $($Process.ExitCode)."
            }
        } catch {}
    }

    # Final post-stop WHEA check (catches errors raised during final burst/de-ramp)
    if ($status -eq 'PASS') {
        $finalWhea = @(Get-WheaEventsSince -SinceUtc $StartUtc -ThreadsPerCore $ThreadsPerCore `
            -PhysicalCores $PhysicalCores -ApicToCoreMap $ApicToCoreMap | Where-Object { $null -ne $_ -and ($null -ne (Get-Prop $_ 'LogicalCore' $null)) })
        if ($finalWhea.Count -gt 0) {
            $status = 'WHEA_ERROR'
            $wheaHit = $finalWhea
            if ($finalWhea[0].LogicalCore -ge 0) { $offendingCore = $finalWhea[0].LogicalCore }
            $reason = "Post-run WHEA Event ID $($finalWhea[0].EventId) (APIC=$($finalWhea[0].ApicId), Core=$offendingCore)"
        }
    }

    return [PSCustomObject]@{
        Status          = $status
        Passed          = ($status -eq 'PASS')
        Reason          = $reason
        ElapsedSec      = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        OffendingCore   = $offendingCore
        WheaEvents      = $wheaHit
        PeakTempC       = [Math]::Round($peakTemp, 2)
        AvgTempC        = if ($tempSamples -gt 0) { [Math]::Round($tempSum / $tempSamples, 2) } else { 0.0 }
        AvgReportedMhz  = if ($clockSamples -gt 0) { [Math]::Round($reportedSum / $clockSamples, 1) } else { 0.0 }
        AvgEffectiveMhz = if ($clockSamples -gt 0) { [Math]::Round($effectiveSum / $clockSamples, 1) } else { 0.0 }
        MinStretchRatio = [Math]::Round($stretchMin, 4)
        AvgVcoreV       = if ($vcoreSamples -gt 0) { [Math]::Round($vcoreSum / $vcoreSamples, 4) } else { 0.0 }
    }
}

function Select-ClockStretchKnee {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$CurvePoints,
        [Parameter(Mandatory)][int]$RoughLimit,
        [double]$MinStretchRatio = 0.965,
        [double]$PerfDropPct = 1.5
    )
    $sorted = @($CurvePoints | Where-Object { $null -ne $_ } | Sort-Object { [int](Get-Prop $_ 'co' 0) } -Descending)
    if ($sorted.Count -eq 0) {
        return [PSCustomObject]@{
            KneeCo      = $RoughLimit
            PeakScore   = 0.0
            TriggeredAt = $null
        }
    }
    $bestScore = 0.0
    $kneeCo = $RoughLimit
    $lastPreRolloverCo = $RoughLimit
    $triggeredPt = $null
    $unstretchedDropThresh = [Math]::Max(3.5, $PerfDropPct * 2.2)

    for ($idx = 0; $idx -lt $sorted.Count; $idx++) {
        $pt = $sorted[$idx]
        $scRaw = Get-Prop $pt 'scoreOpsPerSec' $null
        if ($null -eq $scRaw) { $scRaw = Get-Prop $pt 'opsPerSec' 0 }
        $sc = [double]$scRaw
        $srRaw = Get-Prop $pt 'stretchRatio' $null
        if ($null -eq $srRaw) {
            $sppmVal = Get-Prop $pt 'stretchPpm' $null
            $srRaw = if ($null -ne $sppmVal) { [double]$sppmVal / 1000000.0 } else { 1.0 }
        }
        $sr = [double]$srRaw
        $dropFromPeakPct = if ($bestScore -gt 0) { (($bestScore - $sc) / $bestScore) * 100.0 } else { 0.0 }

        # 1. Hardware APERF/MPERF clock stretching (< 0.965), OR mild ratio sag (< 0.980) paired with throughput drop (> 1.5%)
        $isHardwareStretched = ($sr -gt 0 -and $sr -lt $MinStretchRatio) -or ($sr -gt 0 -and $sr -lt 0.980 -and $dropFromPeakPct -gt $PerfDropPct)

        # 2. Pure throughput regression when APERF/MPERF shows NO stretching (ratio >= 0.980):
        #    Require >3.5% drop AND confirmation by the next more-negative point (if one exists) to ignore 1-sample OS jitter on flat-FMax X3D cores!
        $isConfirmedThroughputCollapse = $false
        if (-not $isHardwareStretched -and $dropFromPeakPct -gt $unstretchedDropThresh) {
            if ($idx -eq ($sorted.Count - 1)) {
                $isConfirmedThroughputCollapse = $true
            } else {
                $nextPt = $sorted[$idx + 1]
                $nextScRaw = Get-Prop $nextPt 'scoreOpsPerSec' $null
                if ($null -eq $nextScRaw) { $nextScRaw = Get-Prop $nextPt 'opsPerSec' 0 }
                $nextSc = [double]$nextScRaw
                $nextSrRaw = Get-Prop $nextPt 'stretchRatio' $null
                if ($null -eq $nextSrRaw) {
                    $nextSppm = Get-Prop $nextPt 'stretchPpm' $null
                    $nextSrRaw = if ($null -ne $nextSppm) { [double]$nextSppm / 1000000.0 } else { 1.0 }
                }
                $nextSr = [double]$nextSrRaw
                $nextDrop = if ($bestScore -gt 0) { (($bestScore - $nextSc) / $bestScore) * 100.0 } else { 0.0 }
                if (($nextSr -gt 0 -and $nextSr -lt 0.980) -or ($nextDrop -gt $unstretchedDropThresh)) {
                    $isConfirmedThroughputCollapse = $true
                }
            }
        }

        if ($isHardwareStretched -or $isConfirmedThroughputCollapse) {
            $triggeredPt = [PSCustomObject]@{
                Co        = [int](Get-Prop $pt 'co' 0)
                Ratio     = $sr
                Score     = $sc
                PeakScore = $bestScore
            }
            $kneeCo = $lastPreRolloverCo
            break
        }

        $curCo = [int](Get-Prop $pt 'co' 0)
        # If a sample already shows mild effective-clock rollover (ratio <= 0.985) with declining throughput,
        # keep $lastPreRolloverCo anchored at the peak unstretched point in case the next step confirms a stretch cliff.
        $isRolloverOnset = ($bestScore -gt 0 -and $sc -lt $bestScore -and $sr -gt 0 -and $sr -le 0.985)
        if ($sc -ge $bestScore) { $bestScore = $sc }
        $kneeCo = $curCo
        if (-not $isRolloverOnset) {
            $lastPreRolloverCo = $curCo
        }
    }

    return [PSCustomObject]@{
        KneeCo      = $kneeCo
        PeakScore   = $bestScore
        TriggeredAt = $triggeredPt
    }
}

function Get-AdaptiveHardCrashBackoffStep {
    param(
        [int]$ConsecutiveCrashes = 1,
        [int]$BaseStep = 2,
        [int]$MaxStep = 6
    )
    $safeBase = [Math]::Max(1, $BaseStep)
    $safeMax = [Math]::Max($safeBase, $MaxStep)
    $count = [Math]::Max(1, $ConsecutiveCrashes)
    return [int][Math]::Min($safeMax, $safeBase * $count)
}

function Get-CoreMaxFailedOffset {
    param($CoreObj)
    if ($null -eq $CoreObj) { return $null }
    $rawList = @(Get-Prop $CoreObj 'failedOffsets' @())
    if ($rawList.Count -eq 0) { return $null }
    $maxVal = $null
    foreach ($item in $rawList) {
        if ($null -eq $item) { continue }
        $iv = [int]$item
        if ($null -eq $maxVal -or $iv -gt $maxVal) {
            $maxVal = $iv
        }
    }
    return $maxVal
}

function Get-NextSafeOffsetAboveFailedFloor {
    param(
        $CoreObj,
        [Parameter(Mandatory)][int]$ProposedOffset,
        [int]$CoMax = 5
    )
    $maxFail = Get-CoreMaxFailedOffset -CoreObj $CoreObj
    if ($null -eq $maxFail) {
        return [PSCustomObject]@{
            Offset           = [Math]::Min($CoMax, $ProposedOffset)
            FloorRaised      = $false
            MaxFailed        = $null
            CeilingExhausted = $false
        }
    }
    $mf = [int]$maxFail
    if ($mf -ge $CoMax) {
        return [PSCustomObject]@{
            Offset           = $CoMax
            FloorRaised      = ($CoMax -gt $ProposedOffset)
            MaxFailed        = $mf
            CeilingExhausted = $true
        }
    }
    if ($ProposedOffset -le $mf) {
        $raised = [Math]::Min($CoMax, $mf + 1)
        return [PSCustomObject]@{
            Offset           = $raised
            FloorRaised      = $true
            MaxFailed        = $mf
            CeilingExhausted = $false
        }
    }
    return [PSCustomObject]@{
        Offset           = [Math]::Min($CoMax, $ProposedOffset)
        FloorRaised      = $false
        MaxFailed        = $mf
        CeilingExhausted = $false
    }
}

function Get-CcdPreferredCoreInfo {
    param(
        [Parameter(Mandatory)]$Cores,
        [int]$TopPreferredPerCcd = 2
    )
    $result = @{}
    if ($null -eq $Cores) { return $result }

    $items = [System.Collections.Generic.List[object]]::new()
    if ($Cores -is [System.Collections.IDictionary]) {
        foreach ($ck in $Cores.Keys) {
            $cObj = $Cores[$ck]
            if ($null -eq $cObj) { continue }
            $lIdx = [int](Get-Prop $cObj 'logicalCore' ([int]$ck))
            $items.Add([PSCustomObject]@{
                LogicalCore  = $lIdx
                Ccd          = [int](Get-Prop $cObj 'ccd' 0)
                CppcPerfRank = [int](Get-Prop $cObj 'cppcPerfRank' 0)
            })
        }
    }
    else {
        foreach ($cObj in @($Cores)) {
            if ($null -eq $cObj) { continue }
            $items.Add([PSCustomObject]@{
                LogicalCore  = [int](Get-Prop $cObj 'logicalCore' 0)
                Ccd          = [int](Get-Prop $cObj 'ccd' 0)
                CppcPerfRank = [int](Get-Prop $cObj 'cppcPerfRank' 0)
            })
        }
    }

    if ($items.Count -eq 0) { return $result }

    $byCcd = @($items | Group-Object -Property Ccd)
    foreach ($grp in $byCcd) {
        $ccdList = @($grp.Group)
        $rankStats = ($ccdList | Measure-Object -Property CppcPerfRank -Minimum -Maximum)
        $maxRank = $rankStats.Maximum
        $minRank = $rankStats.Minimum
        # Require strictly differentiated positive CPPC ranks (minRank < maxRank) so flat/uniform fallback ranks never tag arbitrary cores
        $hasCppc = ($null -ne $maxRank -and $null -ne $minRank -and [int]$maxRank -gt 0 -and ([int]$maxRank -gt [int]$minRank))
        $prefQuota = if ($ccdList.Count -le 1) {
            0
        } elseif ($ccdList.Count -eq 2) {
            [Math]::Min(1, [Math]::Max(0, $TopPreferredPerCcd))
        } else {
            [Math]::Min($ccdList.Count, [Math]::Max(0, $TopPreferredPerCcd))
        }

        $ordered = @($ccdList | Sort-Object `
            @{ Expression = { $_.CppcPerfRank }; Descending = $true }, `
            @{ Expression = { $_.LogicalCore }; Descending = $false })

        $cutoffRank = if ($hasCppc -and $prefQuota -gt 0 -and $ordered.Count -ge $prefQuota) {
            [int]$ordered[$prefQuota - 1].CppcPerfRank
        } else {
            [int]::MaxValue
        }

        $curRankNum = 0
        $prevRankVal = $null
        for ($pos = 0; $pos -lt $ordered.Count; $pos++) {
            $entry = $ordered[$pos]
            if ($hasCppc) {
                if ($null -eq $prevRankVal -or [int]$entry.CppcPerfRank -ne $prevRankVal) {
                    $curRankNum = $pos + 1
                    $prevRankVal = [int]$entry.CppcPerfRank
                }
                $rankInCcd = $curRankNum
            } else {
                $rankInCcd = 0
            }
            # Protect all cores tied at or above the top-N cutoff rank (while excluding flat baseline cores tied at minRank)
            $isPref = ($hasCppc -and $prefQuota -gt 0 -and [int]$entry.CppcPerfRank -ge $cutoffRank -and [int]$entry.CppcPerfRank -gt [int]$minRank)
            $result["$($entry.LogicalCore)"] = [PSCustomObject]@{
                LogicalCore   = [int]$entry.LogicalCore
                Ccd           = [int]$entry.Ccd
                CppcPerfRank  = [int]$entry.CppcPerfRank
                CppcRankInCcd = [int]$rankInCcd
                IsPreferred   = [bool]$isPref
                HasCppcData   = [bool]$hasCppc
            }
        }
    }

    return $result
}

function Select-Phase2NextProbe {
    param(
        [Parameter(Mandatory)][int]$FailBound,
        [Parameter(Mandatory)][int]$PassBound,
        [bool]$ZeroVerified = $false,
        [bool]$PassVerified = $false,
        [bool]$BsInitialized = $false,
        [bool]$IsNegSeeded = $false,
        [Nullable[int]]$SeedOffset = $null,
        [bool]$FailWasHard = $false,
        [double]$BclkMhz = 100.0,
        [int]$CoMin = -40,
        [int]$CoMax = 5,
        [int]$InitialProbe = -6,
        [int]$MaxStep = 6,
        [int]$Granularity = 2,
        [bool]$IsPreferredCore = $false,
        [int]$CppcRankInCcd = 0,
        [int]$PreferredMaxStep = 3
    )
    $gran = [Math]::Max(1, $Granularity)
    $effMaxStep = [Math]::Max(2, $MaxStep)
    $isPref = $IsPreferredCore -or ($CppcRankInCcd -ge 1 -and $CppcRankInCcd -le 2)
    $safeBclk = if ($BclkMhz -ge 95.0 -and $BclkMhz -le 135.0) { $BclkMhz } else { 100.0 }
    $eclkShiftCo = if ($safeBclk -gt 100.25) { [int][Math]::Round(($safeBclk - 100.0) * 8.5) } else { 0 }
    $effectiveVfPass = $PassBound - $eclkShiftCo

    # CPPC-aware decelerating step schedule (replaces fixed -10 jumps):
    # - Top-2 CPPC preferred cores per CCD: -3 (shallow > -12) -> -2 (deep <= -12)
    # - Non-preferred cores: -6 (shallow > -12) -> -4 (mid -12..-24) -> -2 (deep <= -24)
    $effStepCap = if ($isPref) {
        if ($effectiveVfPass -gt -12) {
            [Math]::Min($effMaxStep, [Math]::Max(2, $PreferredMaxStep))
        } else {
            2
        }
    } else {
        if ($effectiveVfPass -gt -12) {
            [Math]::Min($effMaxStep, 6)
        } elseif ($effectiveVfPass -gt -24) {
            [Math]::Min($effMaxStep, 4)
        } else {
            [Math]::Min($effMaxStep, 2)
        }
    }
    $effStepCap = [Math]::Max(1, $effStepCap)

    $isZeroAnchor = $false
    $markInitialized = $false

    if (((-not $IsNegSeeded) -or (-not $PassVerified)) -and (-not $ZeroVerified) -and $FailBound -lt 0 -and $PassBound -ge 0) {
        $probe = 0
        $isZeroAnchor = $true
        $markInitialized = $true
    }
    elseif (-not $PassVerified -and $FailBound -ge 0) {
        $probe = $CoMax
        $markInitialized = $true
    }
    elseif (-not $BsInitialized -and $IsNegSeeded -and $null -ne $SeedOffset) {
        $seedVal = [int]$SeedOffset
        $probe = if ($seedVal -le $CoMin) {
            $CoMin
        } else {
            [Math]::Max($CoMin, [Math]::Min($PassBound - 1, $seedVal - $gran))
        }
        if ($probe -lt ($PassBound - $effStepCap)) {
            $probe = [Math]::Max($CoMin, $PassBound - $effStepCap)
        }
        $markInitialized = $true
    }
    elseif ($FailBound -lt $CoMin) {
        $baseStepDown = if ($isPref) {
            $effStepCap
        } elseif ($PassBound -eq 0 -and $InitialProbe -lt 0) {
            [Math]::Min($effMaxStep, [Math]::Max(2, [Math]::Abs($InitialProbe)))
        } else {
            $effMaxStep
        }
        $stepDown = [Math]::Min($baseStepDown, $effStepCap)
        $probe = [Math]::Max($CoMin, $PassBound - $stepDown)
        $markInitialized = $true
    }
    else {
        $span = $PassBound - $FailBound
        if (-not $PassVerified -and $span -le $gran) {
            $probe = $PassBound
        }
        elseif ($FailWasHard -and $PassVerified -and $span -ge 4) {
            $thirdStep = [Math]::Max([Math]::Min($gran, $span - 1), [int][Math]::Floor($span / 3.0))
            $stepFromPass = [Math]::Min($span - 1, [Math]::Min($effStepCap, $thirdStep))
            $probe = $PassBound - $stepFromPass
        }
        else {
            $mid = [int][Math]::Floor(($FailBound + $PassBound) / 2.0)
            if ($PassVerified -and $mid -lt ($PassBound - $effStepCap)) {
                $probe = [Math]::Max($FailBound + 1, $PassBound - $effStepCap)
            }
            else {
                $probe = $mid
            }
        }
    }

    $probe = [Math]::Max($FailBound + 1, [Math]::Min($CoMax, $probe))
    return [PSCustomObject]@{
        Probe           = [int]$probe
        IsZeroAnchor    = [bool]$isZeroAnchor
        MarkInitialized = [bool]$markInitialized
        EffectiveVfPass = [int]$effectiveVfPass
        EffectiveStep   = [int]$effStepCap
        IsPreferredCore = [bool]$isPref
    }
}

function Get-CurveShaperPerCoreCeilingCap {
    param(
        [Parameter(Mandatory)]$Cores,
        [Parameter(Mandatory)][int]$SafetyBufferCo,
        [int]$ConfigMaxNegMed = -15,
        [int]$ConfigMaxNegHigh = -15,
        [int]$ConfigMaxNegMax = -12,
        [int]$Ccds = 1,
        [AllowNull()][AllowEmptyCollection()][object[]]$CrashHistory = @(),
        $CombinedState = $null,
        [int]$HardCrashBackoffStep = 2,
        [int]$SoftErrorBackoffStep = 1,
        [bool]$IsPboBoostActive = $false,
        [int]$CurveShaperSafetyBackoff = 3,
        [int]$CurveShaperStepSize = 3
    )
    $safeBuf = [Math]::Max(0, $SafetyBufferCo)
    $csBackoff = [Math]::Max(0, $CurveShaperSafetyBackoff)
    $csStep = [Math]::Max(1, $CurveShaperStepSize)
    $absEffectiveCoCapHighMax = if ($Ccds -gt 1) { -36 } else { -38 }
    $absEffectiveCoCapMed = if ($Ccds -gt 1) { -40 } else { -42 }

    $coreList = [System.Collections.Generic.List[object]]::new()
    if ($Cores -is [System.Collections.IDictionary]) {
        foreach ($ck in ($Cores.Keys | Sort-Object { [int]$_ })) {
            $coObj = $Cores[$ck]
            if ($null -eq $coObj) { continue }
            $coreList.Add([PSCustomObject]@{ Index = [int]$ck; Obj = $coObj })
        }
    }
    else {
        foreach ($coObj in @($Cores)) {
            if ($null -eq $coObj) { continue }
            $coreList.Add([PSCustomObject]@{ Index = [int](Get-Prop $coObj 'logicalCore' 0); Obj = $coObj })
        }
    }

    $minFinalCo = 0
    $maxFinalCo = -999
    $hasAnyCore = ($coreList.Count -gt 0)
    $finalCoByCore = @{}
    $maxNegativeFailedByCore = @{}
    $anyNonNegativeFinalCo = $false
    $anyNonNegativeFailedOffset = $false

    foreach ($ci in $coreList) {
        $idx = [int]$ci.Index
        $cObj = $ci.Obj
        $fco = [int](Get-Prop $cObj 'finalRecommendedCo' (Get-Prop $cObj 'combinedLimit' (Get-Prop $cObj 'combinedCandidate' 0)))
        $finalCoByCore[$idx] = $fco
        if ($fco -lt $minFinalCo) { $minFinalCo = $fco }
        if ($fco -gt $maxFinalCo) { $maxFinalCo = $fco }
        if ($fco -ge 0) { $anyNonNegativeFinalCo = $true }

        # Filter per-core failedOffsets strictly to negative failures (< 0), guarding empty lists cleanly,
        # while tracking any non-negative failedOffset (>= 0) so High/Max are clamped to 0.
        $rawFailedList = @(Get-Prop $cObj 'failedOffsets' @())
        $maxNegFail = $null
        foreach ($fItem in $rawFailedList) {
            if ($null -eq $fItem) { continue }
            $fv = [int]$fItem
            if ($fv -ge 0) {
                $anyNonNegativeFailedOffset = $true
            }
            elseif ($null -eq $maxNegFail -or $fv -gt $maxNegFail) {
                $maxNegFail = $fv
            }
        }
        if ($null -ne $maxNegFail) {
            $maxNegativeFailedByCore[$idx] = [int]$maxNegFail
        }
    }

    # Fold non-CurveShaper crashHistory entries into per-core maxNegativeFailed AND Phase 5 ceilings
    $p5CrashEntries = @(@($CrashHistory) | Where-Object {
        $null -ne $_ -and
        ([string](Get-Prop $_ 'phase' '')) -eq 'Phase5_CombinedValidation' -and
        ([string](Get-Prop $_ 'reason' '')) -notmatch '^CurveShaper'
    })
    foreach ($ce in @($CrashHistory)) {
        if ($null -eq $ce) { continue }
        if (([string](Get-Prop $ce 'reason' '')) -match '^CurveShaper') { continue }
        $ceCoreRaw = Get-Prop $ce 'core' $null
        $ceOffRaw = Get-Prop $ce 'offset' $null
        if ($null -ne $ceCoreRaw -and $null -ne $ceOffRaw) {
            $ceCore = [int]$ceCoreRaw
            $ceOff = [int]$ceOffRaw
            if ($finalCoByCore.ContainsKey($ceCore)) {
                if ($ceOff -ge 0) {
                    $anyNonNegativeFailedOffset = $true
                }
                elseif ((-not $maxNegativeFailedByCore.ContainsKey($ceCore)) -or $ceOff -gt [int]$maxNegativeFailedByCore[$ceCore]) {
                    $maxNegativeFailedByCore[$ceCore] = $ceOff
                }
            }
        }
    }

    $hadP5Failure = ($p5CrashEntries.Count -gt 0) -or
                    ([int](Get-Prop $CombinedState 'rounds' 0) -gt 0) -or
                    ([int](Get-Prop $CombinedState 'hardCrashes' 0) -gt 0)
    $p5NegFailOffsets = [System.Collections.Generic.List[int]]::new()
    $p5UnattributedNegFailOffsets = [System.Collections.Generic.List[int]]::new()
    $p5AllCoreNegFailOffsets = [System.Collections.Generic.List[int]]::new()
    $anyNonNegativeUnattrP5Fail = $false
    if ($hadP5Failure) {
        foreach ($ce in $p5CrashEntries) {
            $ceCoreRawP5 = Get-Prop $ce 'core' $null
            $hasKnownCoreP5 = ($null -ne $ceCoreRawP5) -and $finalCoByCore.ContainsKey([int]$ceCoreRawP5)
            if (-not $hasKnownCoreP5) {
                # Skip pre-bisect / intermediate bisect Phase 5 entries already resolved to a single culprit core
                $resolvedBisectCore = Get-Prop $ce 'resolvedByBisectCore' $null
                if ($null -ne $resolvedBisectCore -and $finalCoByCore.ContainsKey([int]$resolvedBisectCore)) {
                    continue
                }
            }
            $ceOff = Get-Prop $ce 'offset' $null
            if ($null -ne $ceOff -and [int]$ceOff -ge 0) {
                $anyNonNegativeFailedOffset = $true
                if (-not $hasKnownCoreP5) {
                    $anyNonNegativeUnattrP5Fail = $true
                }
            }
            elseif ($null -ne $ceOff -and [int]$ceOff -lt 0) {
                $p5NegFailOffsets.Add([int]$ceOff)
                if (-not $hasKnownCoreP5) {
                    $p5UnattributedNegFailOffsets.Add([int]$ceOff)
                }
                $ceReason = [string](Get-Prop $ce 'reason' '')
                if ($ceReason -notmatch 'Combined-Rotate-Core') {
                    $p5AllCoreNegFailOffsets.Add([int]$ceOff)
                }
            }
        }
        if ($p5NegFailOffsets.Count -eq 0) {
            $hadP5Hard = (@($p5CrashEntries | Where-Object { ([string](Get-Prop $_ 'type' '')) -ieq 'HARD_CRASH' }).Count -gt 0) -or
                         ([int](Get-Prop $CombinedState 'hardCrashes' 0) -gt 0)
            $estBackoff = if ($hadP5Hard) { [Math]::Max(1, $HardCrashBackoffStep) } else { [Math]::Max(1, $SoftErrorBackoffStep) }
            foreach ($ci in $coreList) {
                $idxInf = [int]$ci.Index
                $cObjF = $ci.Obj
                $dLimF = Get-Prop $cObjF 'deepIsolatedLimit' $null
                $cLimF = Get-Prop $cObjF 'combinedLimit' (Get-Prop $cObjF 'combinedCandidate' $null)
                if ($null -ne $dLimF -and $null -ne $cLimF -and [int]$cLimF -gt [int]$dLimF) {
                    $inferredFail = [Math]::Max([int]$dLimF, [int]$cLimF - $estBackoff)
                    if ($inferredFail -lt 0) {
                        $p5NegFailOffsets.Add($inferredFail)
                        $p5AllCoreNegFailOffsets.Add($inferredFail)
                        # Fold inferred per-core Phase 5 failure directly into that core's failure floor (not cross-core minFinalCo!)
                        if ((-not $maxNegativeFailedByCore.ContainsKey($idxInf)) -or $inferredFail -gt [int]$maxNegativeFailedByCore[$idxInf]) {
                            $maxNegativeFailedByCore[$idxInf] = $inferredFail
                        }
                    }
                }
            }
        }
    }

    $phase5FailCeiling = if ($p5NegFailOffsets.Count -gt 0) {
        [int](($p5NegFailOffsets | Measure-Object -Maximum).Maximum)
    } else {
        $null
    }
    $phase5UnattributedFailCeiling = if ($p5UnattributedNegFailOffsets.Count -gt 0) {
        [int](($p5UnattributedNegFailOffsets | Measure-Object -Maximum).Maximum)
    } else {
        $null
    }
    $phase5AllCoreFailCeiling = if ($p5AllCoreNegFailOffsets.Count -gt 0) {
        [int](($p5AllCoreNegFailOffsets | Measure-Object -Maximum).Maximum)
    } else {
        $null
    }

    # Dual per-core ceiling invariant across ALL cores with negative failure history maxNegativeFailed[i]:
    #   1. Live probe safety (never touch/cross known crash offset during raw probing):
    #        finalCo[i] + cand >= maxNegativeFailed[i] + 1
    #        => probeCap = (maxNegativeFailed[i] + 1) - finalCo[i]
    #   2. Locked post-backoff safety (preserve full SafetyBufferCo + 1 after +CurveShaperSafetyBackoff):
    #        finalCo[i] + (cand + csBackoff) >= maxNegativeFailed[i] + safeBuf + 1
    #        => finalCap = (maxNegativeFailed[i] + safeBuf + 1 - csBackoff) - finalCo[i]
    #   coreAllowed = Min(0, Max(probeCap, finalCap))
    $perCoreHighMaxCap = [int]::MinValue
    $limitingCore = $null
    $limitingMaxFailed = $null
    $limitingFinalCo = $null
    $limitingSafeFloor = $null

    foreach ($ci in $coreList) {
        $idx = [int]$ci.Index
        if (-not $maxNegativeFailedByCore.ContainsKey($idx)) { continue }
        $mfVal = [int]$maxNegativeFailedByCore[$idx]
        $fcoVal = [int]$finalCoByCore[$idx]
        $probeCap = ($mfVal + 1) - $fcoVal
        $finalCap = ($mfVal + $safeBuf + 1 - $csBackoff) - $fcoVal
        $coreAllowed = [Math]::Min(0, [Math]::Max($probeCap, $finalCap))
        $coreSafeFloor = $mfVal + $safeBuf + 1
        if ($null -eq $limitingCore -or $coreAllowed -gt $perCoreHighMaxCap) {
            $perCoreHighMaxCap = $coreAllowed
            $limitingCore = $idx
            $limitingMaxFailed = $mfVal
            $limitingFinalCo = $fcoVal
            $limitingSafeFloor = $coreSafeFloor
        }
    }
    if ($null -eq $limitingCore) {
        $perCoreHighMaxCap = [Math]::Min($ConfigMaxNegHigh, $ConfigMaxNegMax)
    }

    # Combine per-core invariant with UNATTRIBUTED Phase 5 fail ceiling & absolute effective CO floor
    # (Attributed per-core Phase 5 crashes are already enforced per-core above without falsely comparing Core X's failure against Core Y's minFinalCo!)
    $absHighMaxHeadroom = if ($hasAnyCore) { [Math]::Min(0, $absEffectiveCoCapHighMax - $minFinalCo) } else { 0 }
    $p5HighMaxHeadroom = if ($null -ne $phase5UnattributedFailCeiling) {
        $p5ProbeCap = ([int]$phase5UnattributedFailCeiling + 1) - $minFinalCo
        $p5FinalCap = ([int]$phase5UnattributedFailCeiling + $safeBuf + 1 - $csBackoff) - $minFinalCo
        [Math]::Min(0, [Math]::Max($p5ProbeCap, $p5FinalCap))
    } else {
        [Math]::Min($ConfigMaxNegHigh, $ConfigMaxNegMax)
    }

    $tightHighMaxCap = [Math]::Min(0, [Math]::Max($absHighMaxHeadroom, [Math]::Max($perCoreHighMaxCap, $p5HighMaxHeadroom)))
    if ($anyNonNegativeFinalCo -or $anyNonNegativeFailedOffset) {
        $tightHighMaxCap = 0
    }

    $effectiveMaxNegHigh = [Math]::Min(0, [Math]::Max($ConfigMaxNegHigh, $tightHighMaxCap))
    $effectiveMaxNegMax = [Math]::Min(0, [Math]::Max($ConfigMaxNegMax, $tightHighMaxCap))

    # Protect +200 MHz PBO Max-Freq boost walls from being over-driven by global Max-Freq Curve Shaper
    $maxBoostWallCapped = $false
    if ($IsPboBoostActive) {
        $boostMaxCap = if ($Ccds -gt 1) { -3 } else { -6 }
        if ($effectiveMaxNegMax -lt $boostMaxCap) {
            $effectiveMaxNegMax = $boostMaxCap
            $maxBoostWallCapped = $true
        }
    }

    # Normalize 0-yield caps directly to 0: if the deepest step-quantized probe cannot yield < 0 after +csBackoff
    # (which subsumes ($cap + $csBackoff) >= 0, $cap > -$csStep, and e.g. -5 with step=3, backoff=3 where only -3 is probed), clamp to 0.
    $normalizeZeroYield = {
        param([int]$CapVal)
        if ($CapVal -ge 0) { return 0 }
        $deepestStep = -([int][Math]::Floor([Math]::Abs($CapVal) / $csStep) * $csStep)
        if (($deepestStep -ge 0) -or (($deepestStep + $csBackoff) -ge 0)) { return 0 }
        return $CapVal
    }
    $effectiveMaxNegHigh = & $normalizeZeroYield $effectiveMaxNegHigh
    $effectiveMaxNegMax = & $normalizeZeroYield $effectiveMaxNegMax

    # Medium Frequency (Med / High Temp, Low Temp = 0) polish ceiling:
    # Mid-frequency operates well below single-core +200 MHz peak boost walls and high-frequency all-core peaks,
    # so attributed single-core rotation crashes (core != null) remain governed by absEffectiveCoCapMed.
    # When Phase 5 had an UNATTRIBUTED all-core failure (core == null), fold phase5UnattributedFailCeiling into
    # effectiveMaxNegMed so Med-Freq never over-drives an unattributed shared-rail ceiling!
    # Disabled when any core requires non-negative CO (>= 0) or an unattributed Phase 5 failure occurred at >= 0.
    $p5MedHeadroom = if ($null -ne $phase5UnattributedFailCeiling) {
        $p5MedProbeCap = ([int]$phase5UnattributedFailCeiling + 1) - $minFinalCo
        $p5MedFinalCap = ([int]$phase5UnattributedFailCeiling + $safeBuf + 1 - $csBackoff) - $minFinalCo
        [Math]::Min(0, [Math]::Max($p5MedProbeCap, $p5MedFinalCap))
    } else {
        $ConfigMaxNegMed
    }
    $effectiveMaxNegMed = if ($anyNonNegativeFinalCo -or (-not $hasAnyCore) -or $anyNonNegativeUnattrP5Fail) {
        0
    } else {
        $absMedHeadroom = [Math]::Min(0, $absEffectiveCoCapMed - $minFinalCo)
        $tightMedCap = [Math]::Min(0, [Math]::Max($absMedHeadroom, $p5MedHeadroom))
        $medCap = [Math]::Min(0, [Math]::Max($ConfigMaxNegMed, $tightMedCap))
        & $normalizeZeroYield $medCap
    }

    return [PSCustomObject]@{
        MinFinalCo                    = [int]$minFinalCo
        AbsEffectiveCoCapHighMax      = [int]$absEffectiveCoCapHighMax
        AbsEffectiveCoCapMed          = [int]$absEffectiveCoCapMed
        Phase5FailCeiling             = $phase5FailCeiling
        Phase5UnattributedFailCeiling = $phase5UnattributedFailCeiling
        Phase5AllCoreFailCeiling      = $phase5AllCoreFailCeiling
        LimitingCore                  = $limitingCore
        LimitingMaxFailed             = $limitingMaxFailed
        LimitingFinalCo               = $limitingFinalCo
        LimitingSafeFloor             = $limitingSafeFloor
        PerCoreHighMaxCap             = [int]$perCoreHighMaxCap
        MaxBoostWallCapped            = [bool]$maxBoostWallCapped
        EffectiveMaxNegMed            = [int]$effectiveMaxNegMed
        EffectiveMaxNegHigh           = [int]$effectiveMaxNegHigh
        EffectiveMaxNegMax            = [int]$effectiveMaxNegMax
    }
}

function Test-OpsPerAperfStretch {
    param(
        [double]$BaselineOpsPerAperf = 0.0,
        [AllowNull()][AllowEmptyCollection()][double[]]$WindowOpsPerAperf = @(),
        [double]$MedianOpsPerAperf = 0.0,
        [double]$DropThresholdPct = 3.0,
        [int]$MinValidWindows = 2
    )
    if ($BaselineOpsPerAperf -le 0.0 -or [double]::IsNaN($BaselineOpsPerAperf) -or [double]::IsInfinity($BaselineOpsPerAperf)) {
        return [PSCustomObject]@{
            Evaluated           = $false
            Stretched           = $false
            BaselineOpsPerAperf = 0.0
            MedianOpsPerAperf   = [Math]::Round([Math]::Max(0.0, $MedianOpsPerAperf), 4)
            DropPct             = 0.0
            ValidWindows        = 0
            StretchedWindows    = 0
            Reason              = 'No CO=0 baseline ops_per_APERF available'
        }
    }

    $thresh = [Math]::Max(0.5, $DropThresholdPct)
    $valid = [System.Collections.Generic.List[double]]::new()
    foreach ($w in @($WindowOpsPerAperf)) {
        if ($null -eq $w) { continue }
        $dv = [double]$w
        if ((-not [double]::IsNaN($dv)) -and (-not [double]::IsInfinity($dv)) -and $dv -gt 0.0) {
            $valid.Add($dv)
        }
    }

    if ($valid.Count -ge $MinValidWindows) {
        $sorted = @($valid | Sort-Object)
        $midIdx = [int][Math]::Floor($sorted.Count / 2)
        $med = if (($sorted.Count % 2) -eq 1) {
            [double]$sorted[$midIdx]
        } else {
            ([double]$sorted[$midIdx - 1] + [double]$sorted[$midIdx]) / 2.0
        }
        $dropPct = (($BaselineOpsPerAperf - $med) / $BaselineOpsPerAperf) * 100.0
        $stretchedWins = 0
        foreach ($v in $sorted) {
            $wDrop = (($BaselineOpsPerAperf - $v) / $BaselineOpsPerAperf) * 100.0
            if ($wDrop -ge $thresh) { $stretchedWins++ }
        }
        $neededWins = [int][Math]::Ceiling($sorted.Count / 2.0)
        $isStretched = ($dropPct -ge $thresh) -and ($stretchedWins -ge $neededWins)
        $reason = if ($isStretched) {
            [string]::Format(
                [System.Globalization.CultureInfo]::InvariantCulture,
                'Inline ops_per_APERF micro-stretch: median {0:F2} vs CO=0 baseline {1:F2} (-{2:F2}% >= {3:F1}% across {4}/{5} windows)',
                $med, $BaselineOpsPerAperf, $dropPct, $thresh, $stretchedWins, $sorted.Count
            )
        } else {
            ''
        }
        return [PSCustomObject]@{
            Evaluated           = $true
            Stretched           = [bool]$isStretched
            BaselineOpsPerAperf = [Math]::Round($BaselineOpsPerAperf, 4)
            MedianOpsPerAperf   = [Math]::Round($med, 4)
            DropPct             = [Math]::Round($dropPct, 3)
            ValidWindows        = $sorted.Count
            StretchedWindows    = $stretchedWins
            Reason              = $reason
        }
    }

    if ($MedianOpsPerAperf -gt 0.0 -and (-not [double]::IsNaN($MedianOpsPerAperf)) -and (-not [double]::IsInfinity($MedianOpsPerAperf))) {
        $singleThresh = $thresh * 1.35
        $dropPct = (($BaselineOpsPerAperf - $MedianOpsPerAperf) / $BaselineOpsPerAperf) * 100.0
        $isStretched = ($dropPct -ge $singleThresh)
        $reason = if ($isStretched) {
            [string]::Format(
                [System.Globalization.CultureInfo]::InvariantCulture,
                'Inline ops_per_APERF micro-stretch (single-window): {0:F2} vs CO=0 baseline {1:F2} (-{2:F2}% >= {3:F1}%)',
                $MedianOpsPerAperf, $BaselineOpsPerAperf, $dropPct, $singleThresh
            )
        } else {
            ''
        }
        return [PSCustomObject]@{
            Evaluated           = $true
            Stretched           = [bool]$isStretched
            BaselineOpsPerAperf = [Math]::Round($BaselineOpsPerAperf, 4)
            MedianOpsPerAperf   = [Math]::Round($MedianOpsPerAperf, 4)
            DropPct             = [Math]::Round($dropPct, 3)
            ValidWindows        = 1
            StretchedWindows    = if ($isStretched) { 1 } else { 0 }
            Reason              = $reason
        }
    }

    return [PSCustomObject]@{
        Evaluated           = $false
        Stretched           = $false
        BaselineOpsPerAperf = [Math]::Round($BaselineOpsPerAperf, 4)
        MedianOpsPerAperf   = 0.0
        DropPct             = 0.0
        ValidWindows        = 0
        StretchedWindows    = 0
        Reason              = 'No valid PDH APERF window samples captured'
    }
}

function Get-RapidRebootCooldownPlan {
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$CrashHistory = @(),
        [int]$NormalSettleSec = 25,
        [int]$CooldownSec = 90,
        [int]$WindowMinutes = 10,
        [int]$ThresholdCount = 2,
        [Nullable[DateTime]]$NowUtc = $null
    )
    $now = if ($null -ne $NowUtc) { ([DateTime]$NowUtc).ToUniversalTime() } else { [DateTime]::UtcNow }
    $winMin = [Math]::Max(1, $WindowMinutes)
    $thresh = [Math]::Max(1, $ThresholdCount)
    $normSec = [Math]::Max(0, $NormalSettleSec)
    $coolSec = [Math]::Max($normSec, $CooldownSec)
    $cutoffUtc = $now.AddMinutes(-$winMin)

    $recentHard = 0
    foreach ($entry in @($CrashHistory)) {
        if ($null -eq $entry) { continue }
        $evType = [string](Get-Prop $entry 'type' '')
        if ($evType -ine 'HARD_CRASH') { continue }
        $tsRaw = Get-Prop $entry 'timestampUtc' $null
        $tsUtc = ConvertFrom-UtcTimestamp -Value $tsRaw
        if ($tsUtc -gt [DateTime]::MinValue -and $tsUtc -ge $cutoffUtc -and $tsUtc -le $now.AddMinutes(2)) {
            $recentHard++
        }
    }

    $triggered = ($recentHard -ge $thresh)
    return [PSCustomObject]@{
        Triggered          = $triggered
        RecentHardCrashes  = $recentHard
        WindowMinutes      = $winMin
        Threshold          = $thresh
        EffectiveSettleSec = if ($triggered) { $coolSec } else { $normSec }
    }
}

function ConvertFrom-BcdEditCurrentOutput {
    param(
        [AllowEmptyString()][AllowNull()][string]$RawText = '',
        [int]$ExitCode = 0
    )
    $revertFix = 'Optional for Overnight/FullWeek unattended runs: bcdedit /set "{current}" bootstatuspolicy IgnoreAllFailures (restore later: bcdedit /set "{current}" bootstatuspolicy DisplayAllFailures)'

    if ($ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($RawText)) {
        return [PSCustomObject]@{
            Parsed           = $false
            Status           = 'INFO'
            BootStatusPolicy = ''
            RecoveryEnabled  = ''
            WinReProtected   = $false
            Detail           = "Could not read Windows BCD current boot entry (bcdedit exit=$ExitCode)."
            Fix              = $revertFix
        }
    }

    $hasBcdStructure = ($RawText -imatch '(?m)^\s*(identifier|device|osdevice|path|bootstatuspolicy|recoveryenabled)\s+\S+')
    if (-not $hasBcdStructure) {
        return [PSCustomObject]@{
            Parsed           = $false
            Status           = 'INFO'
            BootStatusPolicy = ''
            RecoveryEnabled  = ''
            WinReProtected   = $false
            Detail           = 'Unrecognized bcdedit /enum "{current}" output (no Windows Boot Loader fields found).'
            Fix              = $revertFix
        }
    }

    $bootPolicy = ''
    $mPolicy = [regex]::Match($RawText, '(?im)^\s*bootstatuspolicy\s+([A-Za-z0-9_]+)\s*$')
    if ($mPolicy.Success) {
        $bootPolicy = $mPolicy.Groups[1].Value.Trim()
    }

    $recRaw = ''
    $mRec = [regex]::Match($RawText, '(?im)^\s*recoveryenabled\s+(\S+)\s*$')
    if ($mRec.Success) {
        $recRaw = $mRec.Groups[1].Value.Trim()
    }

    $recDisabled = ($recRaw -match '^(?i)(no|false|0|nein|non|nie)$') -or ($recRaw -match '^(いいえ|否)$')
    $recNormalized = if ([string]::IsNullOrWhiteSpace($recRaw)) { 'Yes (default)' } elseif ($recDisabled) { 'No' } else { $recRaw }
    $policyDisplay = if ([string]::IsNullOrWhiteSpace($bootPolicy)) { 'DisplayAllFailures (default)' } else { $bootPolicy }

    if ($bootPolicy -ieq 'IgnoreAllFailures' -or $bootPolicy -ieq 'IgnoreShutdownFailures') {
        return [PSCustomObject]@{
            Parsed           = $true
            Status           = 'PASS'
            BootStatusPolicy = $bootPolicy
            RecoveryEnabled  = $recNormalized
            WinReProtected   = $true
            Detail           = "Windows BCD bootstatuspolicy is '$bootPolicy' (recoveryenabled=$recNormalized) — consecutive unexpected crash reboots will not halt at WinRE Automatic Repair."
            Fix              = ''
        }
    }

    if ($recDisabled) {
        return [PSCustomObject]@{
            Parsed           = $true
            Status           = 'PASS'
            BootStatusPolicy = $policyDisplay
            RecoveryEnabled  = 'No'
            WinReProtected   = $true
            Detail           = "Windows BCD recoveryenabled is 'No' (bootstatuspolicy=$policyDisplay) — WinRE Automatic Repair interception is disabled for unattended crash reboots."
            Fix              = ''
        }
    }

    return [PSCustomObject]@{
        Parsed           = $true
        Status           = 'INFO'
        BootStatusPolicy = $policyDisplay
        RecoveryEnabled  = $recNormalized
        WinReProtected   = $false
        Detail           = "Windows BCD uses stock bootstatuspolicy='$policyDisplay' with recoveryenabled='$recNormalized'. Undervolty's 90s CO=0 rapid-reboot cooldown helps avoid WinRE Automatic Repair triggers during unattended runs."
        Fix              = $revertFix
    }
}
