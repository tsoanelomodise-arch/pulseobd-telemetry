<#
.SYNOPSIS
    PulseOBD — Strictly Read-Only All-Variable Windows Bluetooth (COM3) Bridge + Firebase Auto-Sync Relay
.DESCRIPTION
    Connects to the paired OBDII adapter (00:10:CC:4F:36:03, ELM327 v2.1) on COM3 at 38400 baud (8N1),
    includes WinRT uncached RFCOMM service wake-up to prevent Windows semaphore timeouts,
    enforces the Mandatory Read-Only Operational Rule (blocks Mode 04 / clear / write / reset commands),
    uses cooperative Bluetooth RF pacing (-CoexistGapMs) so car audio / headphones / other BT links stay stable,
    discovers and collects ALL available variables across:
      - Adapter AT queries (ATZ, ATI, AT@1, ATRV, ATDP, ATDPN)
      - All 40 Mode 01 PIDs (0100, 0120, 0140 bitmasks + all 37 live/status PIDs 0101..0156)
      - Mode 02 Freeze Frame support (020000)
      - Mode 03 (Stored), Mode 07 (Pending), Mode 0A (Permanent) DTCs
      - All 17 Mode 06 MIDs (0600..06A0 bitmasks + 0601..06A5 yielding all 18 component tests)
      - All 6 Mode 09 PIDs (0900..090A including all 20 IUMPR counters in 0908)
      - All UDS 0x22 ReadDataByIdentifier DIDs on 7E0 -> 7E8 (F187..2001)
    Serves the PulseOBD Web & Mobile app and /api/live JSON stream on port 8765, saves local
    live_telemetry_latest.json, AND automatically connects to Firebase RTDB (when configured via
    -CloudUrl, $env:PULSEOBD_FIREBASE_URL, or untracked local firebase.local.json) or ntfy/Supabase/Webhook
    to save live frames (latest.json) + trip history (history/<sessionId>/frames.json) with dead-zone buffering.
#>
param(
    [string]$ComPort = 'COM3',
    [int]$BaudRate = 38400,
    [int]$HttpPort = 8765,
    [bool]$EnableCloudStream = $true,
    [ValidateSet('auto','ntfy','firebase','supabase','webhook')]
    [string]$CloudProvider = 'auto',
    [string]$CloudChannel = 'auto',
    [string]$CloudUrl = '',
    [string]$SupabaseTable = 'pulseobd_telemetry',
    [string]$CloudApiKey = '',
    [int]$PollIntervalMs = 1500,
    [int]$CloudIntervalMs = 5000,
    [int]$CoexistGapMs = 60,
    [ValidateSet('coexist','audio_priority','shared_release','performance')]
    [string]$BtCoexistMode = 'coexist',
    [bool]$ReleaseBetweenPolls = $false,
    [int]$ReleaseRestMs = 3500,
    [bool]$SaveLocalJson = $true,
    [bool]$SaveCloudHistory = $true,
    [switch]$FullStartupSweep
)

if ($BtCoexistMode -eq 'shared_release') {
    $ReleaseBetweenPolls = $true
    if ($PollIntervalMs -lt 3500) { $PollIntervalMs = 3500 }
    if ($ReleaseRestMs -lt 3500) { $ReleaseRestMs = 3500 }
} elseif ($BtCoexistMode -eq 'audio_priority') {
    if ($PollIntervalMs -lt 2400) { $PollIntervalMs = 2400 }
    if ($CoexistGapMs -lt 85) { $CoexistGapMs = 85 }
} elseif ($BtCoexistMode -eq 'performance') {
    $ReleaseBetweenPolls = $false
    $PollIntervalMs = [Math]::Min($PollIntervalMs, 350)
    $CoexistGapMs = [Math]::Min($CoexistGapMs, 18)
}

$ErrorActionPreference = 'Stop'
try {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    Add-Type -AssemblyName System.Net.Http
} catch {}

$ScriptFolderLeaf = Split-Path $PSScriptRoot -Leaf
$ProjectRoot = if ($ScriptFolderLeaf -ieq 'bridge') { Split-Path $PSScriptRoot -Parent } else { $PSScriptRoot }
$VehicleHistoryRoot = Join-Path $ProjectRoot 'vehicle_history'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Auto-load private local Firebase configuration (gitignored firebase.local.json or env vars)
$LocalConfigCandidates = @(
    (Join-Path $PSScriptRoot 'firebase.local.json'),
    (Join-Path $ProjectRoot 'firebase.local.json')
)
$ExplicitCloudChannel = ($CloudChannel -and $CloudChannel -ne 'auto')
foreach ($cfgFile in $LocalConfigCandidates) {
    if (Test-Path $cfgFile) {
        try {
            $localCfg = Get-Content $cfgFile -Raw | ConvertFrom-Json
            if (-not $CloudUrl -and $localCfg.url) { $CloudUrl = [string]$localCfg.url }
            if (-not $ExplicitCloudChannel -and $localCfg.channel -and $localCfg.channel -ne 'auto') { $CloudChannel = [string]$localCfg.channel }
            if (-not $CloudApiKey -and $localCfg.auth) { $CloudApiKey = [string]$localCfg.auth }
            if ($CloudProvider -eq 'auto' -and $localCfg.provider) { $CloudProvider = [string]$localCfg.provider }
            Write-Host "Loaded private cloud config from $cfgFile" -ForegroundColor DarkGreen
            break
        } catch {
            Write-Warning "Could not parse ${cfgFile}: $($_.Exception.Message)"
        }
    }
}
if (-not $CloudUrl -and $env:PULSEOBD_FIREBASE_URL) { $CloudUrl = $env:PULSEOBD_FIREBASE_URL }
if (-not $CloudApiKey -and $env:PULSEOBD_FIREBASE_AUTH) { $CloudApiKey = $env:PULSEOBD_FIREBASE_AUTH }
if ($env:PULSEOBD_CLOUD_CHANNEL) { $CloudChannel = $env:PULSEOBD_CLOUD_CHANNEL }

if ($CloudProvider -eq 'auto') {
    if ($CloudUrl -and ($CloudUrl -match 'firebaseio\.com|firebasedatabase\.app')) {
        $CloudProvider = 'firebase'
    } else {
        $CloudProvider = 'ntfy'
    }
}

$script:TripSessionId = ''
$script:TripActive = $false
$script:TripSessionSeq = 0
$script:EngineStopConfirmMs = 5000
$script:EngineStoppedSw = New-Object System.Diagnostics.Stopwatch
$script:SessionStartedAt = ''
$script:SessionFrameCount = 0
$ResolvedCloudMethod = 'POST'
$ResolvedCloudUrl = ''
$FirebaseLatestUrl = ''
$FirebaseHistoryFramesUrl = ''
$FirebaseHistoryMetaUrl = ''

function Add-FirebaseAuthQuery {
    param([string]$Url, [string]$Auth)
    if (-not $Url -or -not $Auth) { return $Url }
    $sep = if ($Url.Contains('?')) { '&' } else { '?' }
    return "${Url}${sep}auth=$([Uri]::EscapeDataString($Auth))"
}

function Initialize-CloudEndpointUrls {
    param([string]$ActiveVin)
    if (-not $script:CloudChannel -or $script:CloudChannel -eq 'auto' -or $script:ExplicitCloudChannel -eq $false) {
        if ($ActiveVin) { $script:CloudChannel = $ActiveVin }
    }
    if (-not $script:CloudChannel -or $script:CloudChannel -eq 'auto') {
        $script:CloudChannel = 'AAVZZZ6RZHU112564'
    }

    if ($script:CloudProvider -eq 'ntfy') {
        $ntfyTopic = if ($script:CloudChannel -match '^(?i)pulseobd-') { $script:CloudChannel } else { "pulseobd-$($script:CloudChannel)" }
        $script:ResolvedCloudUrl = "https://ntfy.sh/$([Uri]::EscapeDataString($ntfyTopic))"
        $script:ResolvedCloudMethod = 'POST'
    } elseif ($script:CloudProvider -eq 'firebase') {
        $fbBase = $script:CloudUrl.TrimEnd('/')
        if ($fbBase) {
            $safeCh = [Uri]::EscapeDataString($script:CloudChannel)
            if ($fbBase.EndsWith('/latest.json')) {
                $prefix = $fbBase.Substring(0, $fbBase.Length - 12)
            } elseif ($fbBase.EndsWith('.json')) {
                $prefix = $fbBase.Substring(0, $fbBase.Length - 5)
            } elseif ($fbBase -match '/vehicles/[^/]+$' -or $fbBase -match '/pulseobd/[^/]+$') {
                $prefix = Split-Path $fbBase -Parent
                $prefix = ($prefix -replace '\\','/') + "/$safeCh"
                if ($fbBase -match '/vehicles/[^/]+$' -and (-not $ActiveVin -or $fbBase.EndsWith("/$ActiveVin"))) {
                    $prefix = $fbBase
                }
            } elseif ($fbBase -match '/vehicles$') {
                $prefix = "$fbBase/$safeCh"
            } else {
                $prefix = "$fbBase/vehicles/$safeCh"
            }
            $script:FirebaseLatestUrl = Add-FirebaseAuthQuery -Url "$prefix/latest.json" -Auth $script:CloudApiKey
            if ($script:TripSessionId) {
                $script:FirebaseHistoryFramesUrl = Add-FirebaseAuthQuery -Url "$prefix/history/$($script:TripSessionId)/frames.json" -Auth $script:CloudApiKey
                $script:FirebaseHistoryMetaUrl = Add-FirebaseAuthQuery -Url "$prefix/history/$($script:TripSessionId)/meta.json" -Auth $script:CloudApiKey
            } else {
                $script:FirebaseHistoryFramesUrl = ''
                $script:FirebaseHistoryMetaUrl = ''
            }
            $script:ResolvedCloudUrl = $script:FirebaseLatestUrl
            $script:ResolvedCloudMethod = 'PUT'
        }
    } elseif ($script:CloudProvider -eq 'supabase') {
        $sbBase = $script:CloudUrl.TrimEnd('/')
        if ($sbBase) {
            $script:ResolvedCloudUrl = "$sbBase/rest/v1/$([Uri]::EscapeDataString($script:SupabaseTable))"
        }
        $script:ResolvedCloudMethod = 'POST'
    } else {
        $script:ResolvedCloudUrl = $script:CloudUrl.Trim()
        $script:ResolvedCloudMethod = 'POST'
    }
}

$script:ComOpenFailCount = 0

function Resolve-BtAddressForComPort {
    param([string]$TargetComPort = 'COM3')
    try {
        $pnp = Get-CimInstance Win32_PnPEntity -Filter "Name LIKE '%($TargetComPort)%'" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($pnp -and $pnp.PNPDeviceID -match 'BTHENUM\\DEV_([0-9A-Fa-f]{12})') {
            return [Convert]::ToUInt64($Matches[1], 16)
        }
    } catch {}
    return [uint64]0x0010CC4F3603
}

function Refresh-ObdRfcomm {
    param([string]$TargetComPort = $script:ComPort)
    $dev = $null
    $rfResult = $null
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        })[0]
        function Await([object]$WinRtTask, [Type]$ResultType) {
            $asTask = $asTaskGeneric.MakeGenericMethod($ResultType)
            $netTask = $asTask.Invoke($null, @($WinRtTask))
            if (-not $netTask.Wait(4000)) {
                throw 'WinRT Bluetooth RFCOMM operation timed out after 4s'
            }
            $netTask.Result
        }
        [Windows.Devices.Bluetooth.BluetoothDevice,Windows.Devices.Bluetooth,ContentType=WindowsRuntime] | Out-Null
        [Windows.Devices.Bluetooth.Rfcomm.RfcommDeviceService,Windows.Devices.Bluetooth,ContentType=WindowsRuntime] | Out-Null
        $btAddr = Resolve-BtAddressForComPort -TargetComPort $TargetComPort
        $dev = Await ([Windows.Devices.Bluetooth.BluetoothDevice]::FromBluetoothAddressAsync($btAddr)) ([Windows.Devices.Bluetooth.BluetoothDevice])
        if ($dev) {
            $rfResult = Await ($dev.GetRfcommServicesForIdAsync([Windows.Devices.Bluetooth.Rfcomm.RfcommServiceId]::SerialPort, [Windows.Devices.Bluetooth.BluetoothCacheMode]::Uncached)) ([Windows.Devices.Bluetooth.Rfcomm.RfcommDeviceServicesResult])
        }
    } catch {
        Write-Warning "RFCOMM wake-up note: $($_.Exception.Message)"
    } finally {
        try { if ($rfResult -is [IDisposable]) { $rfResult.Dispose() } } catch {}
        try { if ($dev -is [IDisposable]) { $dev.Dispose() } } catch {}
    }
}

function New-ObdSerialPortInstance {
    param(
        [string]$PortName = 'COM3',
        [int]$PortBaud = 38400
    )
    $sp = New-Object System.IO.Ports.SerialPort $PortName, $PortBaud, 'None', 8, 'One'
    $sp.ReadTimeout = 2000
    $sp.WriteTimeout = 2000
    $sp.DtrEnable = $true
    $sp.RtsEnable = $true
    return $sp
}

function Reset-ObdSerialPort {
    param([System.IO.Ports.SerialPort]$Port)
    $pName = if ($Port -and $Port.PortName) { $Port.PortName } elseif ($script:ComPort) { $script:ComPort } else { 'COM3' }
    $pBaud = if ($Port -and $Port.BaudRate) { $Port.BaudRate } elseif ($script:BaudRate) { $script:BaudRate } else { 38400 }
    if ($Port) {
        try { if ($Port.IsOpen) { $Port.Close() } } catch {}
        try { $Port.Dispose() } catch {}
    }
    Start-Sleep -Milliseconds 150
    return (New-ObdSerialPortInstance -PortName $pName -PortBaud $pBaud)
}

function Test-ReadOnlyCommand {
    param([string]$Cmd)
    $c = ($Cmd -replace '\s+', '').ToUpperInvariant()
    if ($c.StartsWith('AT')) {
        $allowedAt = @('ATZ','ATI','AT@1','ATRV','ATE0','ATL0','ATS0','ATS1','ATH0','ATH1','ATSP0','ATSP6','ATST','ATAT','ATDP','ATDPN','ATSH','ATCRA','ATFCSH','ATFCSD','ATFCSM','ATCM','ATCF','ATMA','ATD')
        foreach ($a in $allowedAt) {
            if ($c.StartsWith($a)) { return $true }
        }
        return $false
    }
    $mode = if ($c.Length -ge 2) { $c.Substring(0, 2) } else { '' }
    if ($mode -in @('04','08','10','11','14','27','28','2E','31','34','36','37')) {
        return $false
    }
    return ($mode -in @('01','02','03','05','06','07','09','0A','22'))
}

function Open-ObdComPort {
    param(
        [System.IO.Ports.SerialPort]$Port,
        [switch]$FastReopen
    )
    if ($Port.IsOpen) {
        $script:ComOpenFailCount = 0
        return $true
    }
    $maxTries = if ($FastReopen) { 2 } else { 3 }
    for ($attempt = 1; $attempt -le $maxTries; $attempt++) {
        try {
            $shouldRefreshRfcomm = (-not $FastReopen -and $attempt -gt 1) -or ($FastReopen -and ($script:ComOpenFailCount -gt 0) -and (($script:ComOpenFailCount % 3) -eq 0) -and $attempt -eq 1)
            if ($shouldRefreshRfcomm) {
                Refresh-ObdRfcomm -TargetComPort $Port.PortName
                Start-Sleep -Milliseconds 500
            } elseif ($attempt -gt 1) {
                Start-Sleep -Milliseconds 350
            }
            $Port.Open()
            Start-Sleep -Milliseconds 120
            $script:ComOpenFailCount = 0
            return $true
        } catch {
            $script:ComOpenFailCount++
            if ($attempt -eq $maxTries) {
                throw "Could not open $($Port.PortName) after $maxTries attempts: $($_.Exception.Message)"
            }
        }
    }
    return $false
}

function Close-ObdComPort {
    param(
        [System.IO.Ports.SerialPort]$Port
    )
    if ($null -eq $Port -or -not $Port.IsOpen) { return }
    try { $Port.DiscardInBuffer() } catch {}
    try { $Port.DiscardOutBuffer() } catch {}
    try { $Port.Close() } catch {}
}

function Invoke-FastElmInit {
    param([System.IO.Ports.SerialPort]$Port)
    $gap = [Math]::Min(35, [Math]::Max(15, $script:CoexistGapMs))
    foreach ($cmd in @('ATE0','ATL0','ATS0','ATH0','ATSP6')) {
        if ($script:BtManualUnlocked -or ([DateTime]::UtcNow -lt $script:BtYieldUntilUtc) -or -not $Port.IsOpen) { return }
        $null = Send-ElmReadOnly $Port $cmd 1200
        if ($gap -gt 0) { Start-Sleep -Milliseconds $gap }
    }
    foreach ($optCmd in @('ATAT2','ATST14')) {
        if ($script:BtManualUnlocked -or ([DateTime]::UtcNow -lt $script:BtYieldUntilUtc) -or -not $Port.IsOpen) { return }
        try { $null = Send-ElmReadOnly $Port $optCmd 900 } catch {}
        if ($gap -gt 0) { Start-Sleep -Milliseconds $gap }
    }
}

$script:AvgElmRttMs = 0

function Send-ElmReadOnly {
    param(
        [System.IO.Ports.SerialPort]$Port,
        [string]$Cmd,
        [int]$TimeoutMs = 2000
    )
    if (-not (Test-ReadOnlyCommand -Cmd $Cmd)) {
        throw "STRICTLY READ-ONLY FIREWALL BLOCKED COMMAND: $Cmd"
    }
    if ($null -eq $Port -or -not $Port.IsOpen) {
        throw "COM port is temporarily yielded/released for Bluetooth coexistence."
    }
    $null = $Port.ReadExisting()
    $Port.Write("$Cmd`r")
    $sb = New-Object System.Text.StringBuilder
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        if (-not $Port.IsOpen) { break }
        if ($Port.BytesToRead -gt 0) {
            $null = $sb.Append($Port.ReadExisting())
            if ($sb.ToString().Contains('>')) { break }
        } else {
            Start-Sleep -Milliseconds 18
        }
    }
    $rtt = [int]$sw.ElapsedMilliseconds
    if ($script:AvgElmRttMs -le 0) { $script:AvgElmRttMs = $rtt }
    else { $script:AvgElmRttMs = [int][Math]::Round($script:AvgElmRttMs * 0.72 + $rtt * 0.28) }
    return ($sb.ToString() -replace '\r', "`n" -replace '>', '').Trim()
}

function Parse-CanDataBytes {
    param([string]$RawResp)
    if (-not $RawResp) { return @() }
    $lines = @($RawResp -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    foreach ($line in $lines) {
        $compact = ($line -replace '\s+', '').ToUpperInvariant()
        if (-not $compact -or $compact -match '^(SEARCHING|BUS|AT|OK|NODATA|UNABLE|ERROR|STOPPED|>)') { continue }
        if ($compact -match '^7E[8-F]([0-9A-F]{2})41[0-9A-F]{2}((?:[0-9A-F]{2})+)$') {
            $pciLen = [Convert]::ToInt32($Matches[1], 16)
            $dataCount = [Math]::Max(0, $pciLen - 2)
            $hexData = $Matches[2]
            $bytes = @()
            for ($i = 0; $i -lt $dataCount -and ($i * 2 + 1) -lt $hexData.Length; $i++) {
                $bytes += [Convert]::ToInt32($hexData.Substring($i * 2, 2), 16)
            }
            return ,$bytes
        }
        if ($compact -match '^41[0-9A-F]{2}((?:[0-9A-F]{2})+)$') {
            $hexData = $Matches[1]
            $bytes = @()
            for ($i = 0; ($i + 1) -lt $hexData.Length; $i += 2) {
                $bytes += [Convert]::ToInt32($hexData.Substring($i, 2), 16)
            }
            return ,$bytes
        }
    }
    return @()
}

function Parse-SupportedPidMask {
    param([string]$BasePidHex, [string]$RawResp)
    $bytes = Parse-CanDataBytes -RawResp $RawResp
    if (-not $bytes -or $bytes.Count -lt 4) { return @() }
    $baseNum = [Convert]::ToInt32($BasePidHex, 16)
    $bitMasks = @(128, 64, 32, 16, 8, 4, 2, 1)
    $list = @()
    for ($bIdx = 0; $bIdx -lt 4; $bIdx++) {
        $val = [int]$bytes[$bIdx]
        for ($bit = 0; $bit -lt 8; $bit++) {
            if (($val -band $bitMasks[$bit]) -ne 0) {
                $pidNum = $baseNum + ($bIdx * 8) + $bit + 1
                $list += ('01' + $pidNum.ToString('X2'))
            }
        }
    }
    return ,$list
}

function Parse-IsoTpAllBytes {
    param([string]$RawResp)
    if (-not $RawResp) { return @() }
    $lines = @($RawResp -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    $frameLines = @($lines | Where-Object { $_ -match '^7E[8-F]\s' })
    if ($frameLines.Count -eq 0) {
        return (Parse-CanDataBytes -RawResp $RawResp)
    }
    $firstTokens = @($frameLines[0] -split '\s+' | Where-Object { $_ -ne '' })
    if ($firstTokens.Count -lt 3) { return @() }
    $pci0 = 0
    try { $pci0 = [Convert]::ToInt32($firstTokens[1], 16) } catch { return @() }
    $out = New-Object System.Collections.ArrayList
    if (($pci0 -band 0xF0) -eq 0x10 -and $firstTokens.Count -ge 4) {
        $lenHi = ($pci0 -band 0x0F) * 256
        $lenLo = [Convert]::ToInt32($firstTokens[2], 16)
        $totalLen = $lenHi + $lenLo
        for ($i = 3; $i -lt $firstTokens.Count; $i++) {
            try { $null = $out.Add([Convert]::ToInt32($firstTokens[$i], 16)) } catch {}
        }
        for ($l = 1; $l -lt $frameLines.Count; $l++) {
            $toks = @($frameLines[$l] -split '\s+' | Where-Object { $_ -ne '' })
            if ($toks.Count -ge 2 -and $toks[1] -match '^2[0-9A-Fa-f]$') {
                for ($j = 2; $j -lt $toks.Count; $j++) {
                    try { $null = $out.Add([Convert]::ToInt32($toks[$j], 16)) } catch {}
                }
            }
        }
        $limit = [Math]::Min($totalLen, $out.Count)
        $sliced = @()
        for ($k = 0; $k -lt $limit; $k++) { $sliced += [int]$out[$k] }
        return ,$sliced
    } elseif (($pci0 -band 0xF0) -eq 0x00) {
        $sfLen = $pci0 -band 0x0F
        $sliced = @()
        for ($i = 0; $i -lt $sfLen -and (2 + $i) -lt $firstTokens.Count; $i++) {
            try { $sliced += [Convert]::ToInt32($firstTokens[2 + $i], 16) } catch {}
        }
        return ,$sliced
    }
    return @()
}

function Decode-IsoTpAscii {
    param([int[]]$Bytes, [int]$SkipCount = 3)
    if ($null -eq $Bytes -or $Bytes.Count -le $SkipCount) { return '' }
    $sb = New-Object System.Text.StringBuilder
    for ($i = $SkipCount; $i -lt $Bytes.Count; $i++) {
        $b = $Bytes[$i]
        if ($b -ge 0x20 -and $b -le 0x7E) {
            $null = $sb.Append([char]$b)
        }
    }
    return $sb.ToString().Trim()
}

function Decode-IsoTpHex {
    param([int[]]$Bytes, [int]$SkipCount = 3)
    if ($null -eq $Bytes -or $Bytes.Count -le $SkipCount) { return '' }
    $sb = New-Object System.Text.StringBuilder
    for ($i = $SkipCount; $i -lt $Bytes.Count; $i++) {
        $null = $sb.Append($Bytes[$i].ToString('X2'))
    }
    return $sb.ToString()
}

function Get-SafeVinName {
    param([string]$RawVin, [string]$FallbackPart)
    if ($RawVin) {
        $clean = ($RawVin.ToUpperInvariant() -replace '[^A-Z0-9]', '')
        if ($clean.Length -ge 6) { return $clean }
    }
    if ($FallbackPart) {
        $cleanPart = ($FallbackPart.ToUpperInvariant() -replace '[^A-Z0-9_-]', '')
        if ($cleanPart.Length -ge 4) { return "ECU_$cleanPart" }
    }
    return 'UNKNOWN_VEHICLE_' + (Get-Date).ToUniversalTime().ToString('yyyyMMdd')
}

function Resolve-VehicleIdentity {
    param($StaticSession)
    $rawVin = ''
    if ($StaticSession.Mode09 -and $StaticSession.Mode09['0902']) {
        $rawVin = Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Mode09['0902']) -SkipCount 3
    }
    if ((-not $rawVin -or ($rawVin -replace '[^A-Z0-9]', '').Length -lt 6) -and $StaticSession.Uds7E0 -and $StaticSession.Uds7E0['F190']) {
        $rawVin = Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Uds7E0['F190']) -SkipCount 3
    }

    $partNum = if ($StaticSession.Uds7E0 -and $StaticSession.Uds7E0['F187']) { Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Uds7E0['F187']) -SkipCount 3 } else { '' }
    $swVer   = if ($StaticSession.Uds7E0 -and $StaticSession.Uds7E0['F189']) { Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Uds7E0['F189']) -SkipCount 3 } else { '' }
    $hwPart  = if ($StaticSession.Uds7E0 -and $StaticSession.Uds7E0['F191']) { Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Uds7E0['F191']) -SkipCount 3 } else { '' }
    $engine  = if ($StaticSession.Uds7E0 -and $StaticSession.Uds7E0['F197']) { Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Uds7E0['F197']) -SkipCount 3 } else { '' }
    $asamNm  = if ($StaticSession.Uds7E0 -and $StaticSession.Uds7E0['F19E']) { Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Uds7E0['F19E']) -SkipCount 3 } else { '' }
    $asamVer = if ($StaticSession.Uds7E0 -and $StaticSession.Uds7E0['F1A2']) { Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Uds7E0['F1A2']) -SkipCount 3 } else { '' }
    $hwVer   = if ($StaticSession.Uds7E0 -and $StaticSession.Uds7E0['F1A3']) { Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Uds7E0['F1A3']) -SkipCount 3 } else { '' }
    $calid   = if ($StaticSession.Mode09 -and $StaticSession.Mode09['0904']) { Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Mode09['0904']) -SkipCount 3 } else { '' }
    $cvn     = if ($StaticSession.Mode09 -and $StaticSession.Mode09['0906']) { Decode-IsoTpHex   -Bytes (Parse-IsoTpAllBytes $StaticSession.Mode09['0906']) -SkipCount 3 } else { '' }
    $ecuName = if ($StaticSession.Mode09 -and $StaticSession.Mode09['090A']) { (Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $StaticSession.Mode09['090A']) -SkipCount 3) -replace '\s+', '' } else { '' }

    $vin = Get-SafeVinName -RawVin $rawVin -FallbackPart $partNum
    if (-not $engine -and $ecuName) { $engine = $ecuName }
    $label = if ($vin -eq 'AAVZZZ6RZHU112564') {
        "VW Polo 1.2L TSI ($engine)"
    } elseif ($engine) {
        "$vin ($engine)"
    } else {
        "Vehicle $vin"
    }

    return [ordered]@{
        vin             = $vin
        label           = $label
        engine          = $engine
        ecuName         = $ecuName
        partNumber      = $partNum
        softwareVersion = $swVer
        hardwarePart    = $hwPart
        hardwareVersion = $hwVer
        asamDataset     = $asamNm
        asamVersion     = $asamVer
        calid           = $calid
        cvn             = $cvn
        protocol        = "$($StaticSession.ATDP) ($($StaticSession.ATDPN))"
        adapter         = [ordered]@{
            ATI  = $StaticSession.ATI
            AT1  = $StaticSession.AT1
            ATDP = $StaticSession.ATDP
        }
    }
}

$script:SessionFrames = New-Object System.Collections.ArrayList
$script:SessionCsvWrittenHeader = $false

function ConvertTo-PlainOrdered {
    param($Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        $ht = [ordered]@{}
        foreach ($k in $Obj.Keys) { $ht[$k] = ConvertTo-PlainOrdered $Obj[$k] }
        return $ht
    }
    if ($Obj -is [PSCustomObject]) {
        $ht = [ordered]@{}
        foreach ($p in $Obj.PSObject.Properties) { $ht[$p.Name] = ConvertTo-PlainOrdered $p.Value }
        return $ht
    }
    if (($Obj -is [System.Collections.IEnumerable]) -and -not ($Obj -is [string])) {
        $arr = New-Object System.Collections.ArrayList
        foreach ($item in $Obj) { $null = $arr.Add((ConvertTo-PlainOrdered $item)) }
        return ,$arr.ToArray()
    }
    return $Obj
}

function Write-JsonFileNoBom {
    param([string]$FilePath, $DataObj, [int]$Depth = 8)
    $parent = Split-Path $FilePath -Parent
    if ($parent -and -not (Test-Path $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    $json = ($DataObj | ConvertTo-Json -Depth $Depth) + "`n"
    [System.IO.File]::WriteAllText($FilePath, $json, $script:Utf8NoBom)
}

function Upsert-ProjectVehicleFiles {
    param(
        [string]$HistoryRoot,
        $VehicleInfo,
        [string]$SessionId,
        [string]$SessionStartedAt,
        [string]$TransportLabel,
        $FramesArray,
        $LatestMetrics,
        $StaticDump,
        [string]$SourceTag = 'com3_bridge',
        [string]$SessionEndedAt = '',
        [string]$TripStatus = 'recording',
        [string]$EndReason = ''
    )
    if (-not $HistoryRoot) { return $null }
    $safeVin = Get-SafeVinName -RawVin ([string]$VehicleInfo.vin) -FallbackPart ([string]$VehicleInfo.partNumber)
    $vinDir = Join-Path $HistoryRoot $safeVin
    $sessDir = Join-Path $vinDir 'sessions'
    if (-not (Test-Path $sessDir)) {
        $null = New-Item -ItemType Directory -Path $sessDir -Force
    }

    $profilePath = Join-Path $vinDir 'vehicle_profile.json'
    $latestPath  = Join-Path $vinDir 'latest.json'
    $indexPath   = Join-Path $HistoryRoot 'vehicles_index.json'

    $existingProfile = $null
    if (Test-Path $profilePath) {
        try { $existingProfile = ConvertTo-PlainOrdered (Get-Content $profilePath -Raw | ConvertFrom-Json) } catch {}
    }

    $framesList = @($FramesArray)
    $maxRpm = 0.0; $maxSpd = 0; $maxCool = 0
    foreach ($fr in $framesList) {
        if ($null -eq $fr) { continue }
        $r = 0.0; $sp = 0; $co = 0
        try { $r = [double]$fr['rpm'] } catch { try { $r = [double]$fr.rpm } catch {} }
        try { $sp = [int]$fr['spd'] } catch { try { $sp = [int]$fr.spd } catch {} }
        try { $co = [int]$fr['coolant'] } catch { try { $co = [int]$fr.coolant } catch {} }
        if ($r -gt $maxRpm) { $maxRpm = $r }
        if ($sp -gt $maxSpd) { $maxSpd = $sp }
        if ($co -gt $maxCool) { $maxCool = $co }
    }
    $nowIso = (Get-Date).ToUniversalTime().ToString('o')
    if ($LatestMetrics -and $LatestMetrics['timestamp']) { $nowIso = [string]$LatestMetrics['timestamp'] }
    elseif ($LatestMetrics -and $LatestMetrics['ts']) { $nowIso = [string]$LatestMetrics['ts'] }

    $sessFileRel = "sessions/$SessionId.json"
    if ($SessionId) {
        $sessionObj = [ordered]@{
            id               = $SessionId
            vin              = $safeVin
            vehicleLabel     = $VehicleInfo.label
            engine           = $VehicleInfo.engine
            partNumber       = $VehicleInfo.partNumber
            transport        = $TransportLabel
            readOnlyEnforced = $true
            startedAt        = $SessionStartedAt
            updatedAt        = $nowIso
            endedAt          = if ($SessionEndedAt) { $SessionEndedAt } else { $null }
            status           = $TripStatus
            endReason        = $EndReason
            sampleCount      = $framesList.Count
            maxRpm           = $maxRpm
            maxSpd           = $maxSpd
            maxCoolant       = $maxCool
            frames           = $framesList
        }
        if ($StaticDump) { $sessionObj['staticDump'] = $StaticDump }
        Write-JsonFileNoBom -FilePath (Join-Path $sessDir "$SessionId.json") -DataObj $sessionObj -Depth 8
    }

    $mergedSessions = New-Object System.Collections.ArrayList
    if ($existingProfile -and $existingProfile['sessions']) {
        foreach ($es in @($existingProfile['sessions'])) {
            $esId = if ($es -is [System.Collections.IDictionary]) { $es['id'] } else { $es.id }
            if ($esId -and $esId -ne $SessionId) {
                $null = $mergedSessions.Add($es)
            }
        }
    }
    if ($SessionId) {
        $sessMetaEntry = [ordered]@{
            id          = $SessionId
            startedAt   = $SessionStartedAt
            updatedAt   = $nowIso
            endedAt     = if ($SessionEndedAt) { $SessionEndedAt } else { $null }
            status      = $TripStatus
            endReason   = $EndReason
            transport   = $TransportLabel
            sampleCount = $framesList.Count
            maxRpm      = $maxRpm
            maxSpd      = $maxSpd
            maxCoolant  = $maxCool
            file        = $sessFileRel
        }
        $null = $mergedSessions.Add($sessMetaEntry)
    }

    $firstSeen = if ($existingProfile -and $existingProfile['firstSeenAt']) { $existingProfile['firstSeenAt'] } elseif ($SessionStartedAt) { $SessionStartedAt } else { $nowIso }
    $profileObj = [ordered]@{
        vin             = $safeVin
        label           = if ($VehicleInfo.label) { $VehicleInfo.label } elseif ($existingProfile -and $existingProfile['label']) { $existingProfile['label'] } else { "Vehicle $safeVin" }
        engine          = if ($VehicleInfo.engine) { $VehicleInfo.engine } elseif ($existingProfile) { $existingProfile['engine'] } else { '' }
        ecuName         = if ($VehicleInfo.ecuName) { $VehicleInfo.ecuName } elseif ($existingProfile) { $existingProfile['ecuName'] } else { '' }
        partNumber      = if ($VehicleInfo.partNumber) { $VehicleInfo.partNumber } elseif ($existingProfile) { $existingProfile['partNumber'] } else { '' }
        softwareVersion = if ($VehicleInfo.softwareVersion) { $VehicleInfo.softwareVersion } elseif ($existingProfile) { $existingProfile['softwareVersion'] } else { '' }
        hardwarePart    = if ($VehicleInfo.hardwarePart) { $VehicleInfo.hardwarePart } elseif ($existingProfile) { $existingProfile['hardwarePart'] } else { '' }
        hardwareVersion = if ($VehicleInfo.hardwareVersion) { $VehicleInfo.hardwareVersion } elseif ($existingProfile) { $existingProfile['hardwareVersion'] } else { '' }
        asamDataset     = if ($VehicleInfo.asamDataset) { $VehicleInfo.asamDataset } elseif ($existingProfile) { $existingProfile['asamDataset'] } else { '' }
        asamVersion     = if ($VehicleInfo.asamVersion) { $VehicleInfo.asamVersion } elseif ($existingProfile) { $existingProfile['asamVersion'] } else { '' }
        calid           = if ($VehicleInfo.calid) { $VehicleInfo.calid } elseif ($existingProfile) { $existingProfile['calid'] } else { '' }
        cvn             = if ($VehicleInfo.cvn) { $VehicleInfo.cvn } elseif ($existingProfile) { $existingProfile['cvn'] } else { '' }
        protocol        = if ($VehicleInfo.protocol) { $VehicleInfo.protocol } elseif ($existingProfile) { $existingProfile['protocol'] } else { '' }
        firstSeenAt     = $firstSeen
        lastSeenAt      = $nowIso
        sessionCount    = $mergedSessions.Count
        sessions        = $mergedSessions.ToArray()
    }
    Write-JsonFileNoBom -FilePath $profilePath -DataObj $profileObj -Depth 7

    $latestSummary = [ordered]@{
        rpm           = 0
        spd           = 0
        coolant       = 0
        volt          = 0
        fuel          = 0
        dtcCount      = 0
        engineRunning = $false
    }
    if ($LatestMetrics) {
        $latestSummary.rpm           = $LatestMetrics['rpm']
        $latestSummary.spd           = $LatestMetrics['spd']
        $latestSummary.coolant       = $LatestMetrics['coolant']
        $latestSummary.volt          = $LatestMetrics['volt']
        $latestSummary.fuel          = $LatestMetrics['fuel']
        $latestSummary.dtcCount      = $LatestMetrics['dtcCount']
        $latestSummary.engineRunning = $LatestMetrics['engineRunning']

        $latestDoc = [ordered]@{
            v             = 3
            ts            = $nowIso
            vin           = $safeVin
            vehicleLabel  = $profileObj.label
            sessionId     = $SessionId
            src           = $SourceTag
            variableCount = 124
            metrics       = $LatestMetrics
        }
        Write-JsonFileNoBom -FilePath $latestPath -DataObj $latestDoc -Depth 7
    }

    $existingIndex = $null
    if (Test-Path $indexPath) {
        try { $existingIndex = ConvertTo-PlainOrdered (Get-Content $indexPath -Raw | ConvertFrom-Json) } catch {}
    }
    $mergedVehicles = New-Object System.Collections.ArrayList
    if ($existingIndex -and $existingIndex['vehicles']) {
        foreach ($ev in @($existingIndex['vehicles'])) {
            $evVin = if ($ev -is [System.Collections.IDictionary]) { $ev['vin'] } else { $ev.vin }
            if ($evVin -and $evVin -ne $safeVin) {
                $null = $mergedVehicles.Add($ev)
            }
        }
    }
    $null = $mergedVehicles.Add([ordered]@{
        vin             = $safeVin
        label           = $profileObj.label
        engine          = $profileObj.engine
        ecuName         = $profileObj.ecuName
        partNumber      = $profileObj.partNumber
        softwareVersion = $profileObj.softwareVersion
        hardwarePart    = $profileObj.hardwarePart
        hardwareVersion = $profileObj.hardwareVersion
        calid           = $profileObj.calid
        cvn             = $profileObj.cvn
        firstSeenAt     = $profileObj.firstSeenAt
        lastSeenAt      = $profileObj.lastSeenAt
        sessionCount    = $profileObj.sessionCount
        latestSummary   = $latestSummary
        profilePath     = "vehicle_history/$safeVin/vehicle_profile.json"
        latestPath      = "vehicle_history/$safeVin/latest.json"
        sessionsDir     = "vehicle_history/$safeVin/sessions"
        serviceLogPath  = "vehicle_history/$safeVin/service_log.json"
    })
    $indexDoc = [ordered]@{
        version   = 1
        updatedAt = (Get-Date).ToUniversalTime().ToString('o')
        note      = 'Per-vehicle telemetry archive inside the PulseOBD project folder. Each new vehicle gets its own <VIN>/ subfolder and individual session records.'
        vehicles  = $mergedVehicles.ToArray()
    }
    Write-JsonFileNoBom -FilePath $indexPath -DataObj $indexDoc -Depth 8
    return [ordered]@{
        vin         = $safeVin
        profilePath = $profilePath
        indexPath   = $indexPath
        sessionCount = $profileObj.sessionCount
    }
}

function Save-BridgeFrameToProjectFolder {
    param(
        [string]$HistoryRoot,
        $VehicleInfo,
        [string]$SessionId,
        [string]$SessionStartedAt,
        $Payload,
        [switch]$ForceJsonFlush
    )
    if (-not $HistoryRoot -or -not $Payload) { return }
    $safeVin = Get-SafeVinName -RawVin ([string]$VehicleInfo.vin) -FallbackPart ([string]$VehicleInfo.partNumber)
    $sessDir = Join-Path (Join-Path $HistoryRoot $safeVin) 'sessions'
    if (-not (Test-Path $sessDir)) {
        $null = New-Item -ItemType Directory -Path $sessDir -Force
    }
    $frameObj = [ordered]@{
        ts            = $Payload.timestamp
        src           = 'com3_bridge'
        rpm           = $Payload.rpm
        spd           = $Payload.spd
        load          = $Payload.load
        absLoad       = $Payload.absLoad
        coolant       = $Payload.coolant
        iat           = $Payload.iat
        amb           = $Payload.amb
        cat           = $Payload.cat
        stft          = $Payload.stft
        ltft          = $Payload.ltft
        secO2Trim     = $Payload.secO2Trim
        map           = $Payload.map
        baro          = $Payload.baro
        rail          = $Payload.rail
        timing        = $Payload.timing
        thr           = $Payload.thr
        thrB          = $Payload.thrB
        relThr        = $Payload.relThr
        actThr        = $Payload.actThr
        pedalD        = $Payload.pedalD
        pedalE        = $Payload.pedalE
        o2s1          = $Payload.o2s1
        o2s2          = $Payload.o2s2
        lambda        = $Payload.lambda
        fuel          = $Payload.fuel
        evap          = $Payload.evap
        volt          = $Payload.volt
        runtime       = $Payload.runtime
        milOn         = $Payload.milOn
        dtcCount      = $Payload.dtcCount
        engineRunning = $Payload.engineRunning
    }
    $null = $script:SessionFrames.Add($frameObj)

    $csvPath = Join-Path $sessDir "$SessionId.csv"
    if (-not $script:SessionCsvWrittenHeader -and -not (Test-Path $csvPath)) {
        $hdr = "timestamp,vin,rpm,spd,load,coolant,iat,amb,cat,stft,ltft,map,baro,rail,timing,thr,pedalD,o2s1,o2s2,lambda,fuel,evap,volt,runtime,dtcCount`r`n"
        [System.IO.File]::WriteAllText($csvPath, $hdr, $script:Utf8NoBom)
        $script:SessionCsvWrittenHeader = $true
    }
    $csvRow = "$($frameObj.ts),$safeVin,$($frameObj.rpm),$($frameObj.spd),$($frameObj.load),$($frameObj.coolant),$($frameObj.iat),$($frameObj.amb),$($frameObj.cat),$($frameObj.stft),$($frameObj.ltft),$($frameObj.map),$($frameObj.baro),$($frameObj.rail),$($frameObj.timing),$($frameObj.thr),$($frameObj.pedalD),$($frameObj.o2s1),$($frameObj.o2s2),$($frameObj.lambda),$($frameObj.fuel),$($frameObj.evap),$($frameObj.volt),$($frameObj.runtime),$($frameObj.dtcCount)`r`n"
    [System.IO.File]::AppendAllText($csvPath, $csvRow, $script:Utf8NoBom)

    if ($ForceJsonFlush -or $script:SessionFrames.Count -eq 1 -or ($script:SessionFrames.Count % 15 -eq 0)) {
        $staticArg = if ($script:SessionFrames.Count -le 1) { $Payload.staticDump } else { $null }
        $null = Upsert-ProjectVehicleFiles -HistoryRoot $HistoryRoot -VehicleInfo $VehicleInfo -SessionId $SessionId -SessionStartedAt $SessionStartedAt -TransportLabel 'COM3 · ELM327 v2.1 (38400 8N1)' -FramesArray $script:SessionFrames.ToArray() -LatestMetrics $frameObj -StaticDump $staticArg -SourceTag 'com3_bridge' -TripStatus 'recording'
    }
}

function Start-BridgeAutoTrip {
    param(
        $VehicleInfo,
        [double]$StartRpm = 0
    )
    $script:TripSessionSeq++
    $utcStamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
    $newId = "drive-${utcStamp}-t$($script:TripSessionSeq)"
    $script:TripSessionId = $newId
    $script:SessionStartedAt = (Get-Date).ToUniversalTime().ToString('o')
    $script:SessionFrameCount = 0
    $script:SessionFrames.Clear()
    $script:SessionCsvWrittenHeader = $false
    $script:TripActive = $true
    $script:EngineStoppedSw.Reset()
    if ($VehicleInfo -and $VehicleInfo.vin) {
        Initialize-CloudEndpointUrls -ActiveVin ([string]$VehicleInfo.vin)
    }
    Write-Host "[AUTO-TRIP] Engine running ($([Math]::Round($StartRpm)) RPM) -> started trip $($script:TripSessionId)" -ForegroundColor Green
}

function Stop-BridgeAutoTrip {
    param(
        [string]$HistoryRoot,
        $VehicleInfo,
        [string]$Reason = 'engine_off',
        $HttpClient = $null,
        $StaticDump = $null
    )
    if (-not $script:TripActive) {
        $script:EngineStoppedSw.Reset()
        return
    }
    $finId = $script:TripSessionId
    $finStart = $script:SessionStartedAt
    $finCount = $script:SessionFrames.Count
    $endedIso = (Get-Date).ToUniversalTime().ToString('o')
    $metaUrlSnapshot = $script:FirebaseHistoryMetaUrl

    if ($finId -and $finCount -gt 0 -and $HistoryRoot -and $VehicleInfo) {
        try {
            $lastFr = $script:SessionFrames[$script:SessionFrames.Count - 1]
            $null = Upsert-ProjectVehicleFiles -HistoryRoot $HistoryRoot -VehicleInfo $VehicleInfo -SessionId $finId -SessionStartedAt $finStart -TransportLabel 'COM3 · ELM327 v2.1 (38400 8N1)' -FramesArray $script:SessionFrames.ToArray() -LatestMetrics $lastFr -StaticDump $StaticDump -SourceTag 'com3_bridge' -SessionEndedAt $endedIso -TripStatus 'completed' -EndReason $Reason
        } catch {
            Write-Warning "Auto-trip finalize archive note: $($_.Exception.Message)"
        }
    }

    if ($finId -and $finCount -gt 0 -and $script:CloudProvider -eq 'firebase' -and $script:SaveCloudHistory -and $metaUrlSnapshot -and $null -ne $HttpClient) {
        try {
            $finMetaBody = ([ordered]@{
                id          = $finId
                vin         = if ($VehicleInfo) { [string]$VehicleInfo.vin } else { '' }
                transport   = 'com3_bridge'
                startedAt   = $finStart
                updatedAt   = $endedIso
                endedAt     = $endedIso
                status      = 'completed'
                endReason   = $Reason
                sampleCount = $finCount
            } | ConvertTo-Json -Compress)
            $null = Invoke-CloudRequest -Client $HttpClient -Method 'PATCH' -Url $metaUrlSnapshot -JsonBody $finMetaBody -Provider $script:CloudProvider -ApiKey $script:CloudApiKey
        } catch {}
    }

    Write-Host "[AUTO-TRIP] Engine stopped ($Reason) -> finalized trip $finId ($finCount frame(s)). Ready for next engine start." -ForegroundColor Yellow
    $script:TripActive = $false
    $script:TripSessionId = ''
    $script:SessionStartedAt = ''
    $script:SessionFrameCount = 0
    $script:SessionFrames.Clear()
    $script:SessionCsvWrittenHeader = $false
    $script:EngineStoppedSw.Reset()
    if ($VehicleInfo -and $VehicleInfo.vin) {
        Initialize-CloudEndpointUrls -ActiveVin ([string]$VehicleInfo.vin)
    }
}

$script:CachedRawMap = [ordered]@{}
$script:CachedBytesMap = @{}
$script:CachedAtrv = ''
$script:CachedM03 = ''
$script:CachedM07 = ''
$script:PollCycleIndex = 0
$script:IdleOffCycles = 0
$script:ParkedLowPower = $false
$script:LastRfDutyPct = 10
$script:SupportedMode01Set = New-Object 'System.Collections.Generic.HashSet[string]'
$script:PidMissMap = @{}
$script:FastMode01Pids  = @('010C','010D','010B','0104')
$script:AudioMode01Pids = @('010C','010D')
$script:PerfMode01Pids  = @('010C','010D','010B','0104','0123','0111')
$script:InitCorePids    = @('010C','010D','010B','0104','0105','012F','0142')
$script:ExtMode01Pids   = @(
    '0105','010F','0123','0111','0142','012F','0106','0107','013C','0149','010E','0144',
    '0101','0103','0113','0114','0115','011C','011F','0121','012E','0130','0131','0133',
    '0141','0143','0145','0146','0147','014A','014C','0151','0156'
)

$script:BtYieldUntilUtc = [DateTime]::MinValue
$script:BtYieldReleasePort = $false
$script:BtManualUnlocked = $false

function Get-BtCoexistStatus {
    param([System.IO.Ports.SerialPort]$Port, [string]$PortName = 'COM3')
    if (-not $PortName) { $PortName = if ($script:ComPort) { $script:ComPort } else { 'COM3' } }
    $nowUtc = [DateTime]::UtcNow
    $remMs = 0
    if ($script:BtYieldUntilUtc -gt $nowUtc) {
        $remMs = [int][Math]::Ceiling(($script:BtYieldUntilUtc - $nowUtc).TotalMilliseconds)
    }
    $isOpen = ($null -ne $Port -and $Port.IsOpen)
    $stateStr = if ($script:BtManualUnlocked) {
        'unlocked'
    } elseif ($remMs -gt 0) {
        'yielding'
    } elseif ($script:ReleaseBetweenPolls -and -not $isOpen) {
        'shared_idle'
    } elseif ($isOpen) {
        'connected'
    } else {
        'standby'
    }
    return [ordered]@{
        mode             = $script:BtCoexistMode
        state            = $stateStr
        port             = $PortName
        portOpen         = $isOpen
        yielding         = ($remMs -gt 0)
        yieldRemainingMs = $remMs
        manualUnlocked   = [bool]$script:BtManualUnlocked
        releaseBetween   = [bool]$script:ReleaseBetweenPolls
        pollRestMs       = $script:PollIntervalMs
        gapMs            = $script:CoexistGapMs
        avgRttMs         = $script:AvgElmRttMs
        dutyPct          = $script:LastRfDutyPct
        parkedLowPower   = [bool]$script:ParkedLowPower
    }
}

function Test-PidAllowedForPolling {
    param([string]$PidCode)
    if ($script:SupportedMode01Set.Count -gt 0 -and -not $script:SupportedMode01Set.Contains($PidCode)) {
        return $false
    }
    if ($script:PidMissMap.ContainsKey($PidCode)) {
        $m = $script:PidMissMap[$PidCode]
        if ($m.SkipUntil -gt [DateTime]::UtcNow) { return $false }
    }
    return $true
}

function Read-AllLiveTelemetry {
    param(
        [System.IO.Ports.SerialPort]$Port,
        [string[]]$PidList,
        [hashtable]$StaticSession,
        $VehicleInfo,
        [int]$GapMs = 60,
        [switch]$FullSweep
    )
    $script:PollCycleIndex++
    $nowUtc = [DateTime]::UtcNow
    $isParked = ($script:IdleOffCycles -ge 2)
    $script:ParkedLowPower = $isParked

    if ($FullSweep) {
        $pidsToQuery = @($PidList | Where-Object { Test-PidAllowedForPolling $_ })
        if ($pidsToQuery.Count -eq 0) { $pidsToQuery = $PidList }
        $queryAtrv = $true
        $queryDtc = $true
    } elseif ($script:CachedBytesMap.Count -eq 0) {
        $pidsToQuery = @($script:InitCorePids | Where-Object { Test-PidAllowedForPolling $_ })
        if ($pidsToQuery.Count -eq 0) { $pidsToQuery = $script:InitCorePids }
        $queryAtrv = $true
        $queryDtc = $false
    } elseif ($isParked) {
        $parkedPool = @('0142','0105','012F')
        $parkedExt = $parkedPool[($script:PollCycleIndex % $parkedPool.Count)]
        $pidsToQuery = @('010C', $parkedExt)
        $queryAtrv = (($script:PollCycleIndex % 3) -eq 0)
        $queryDtc  = $false
    } else {
        $coreList = switch ($script:BtCoexistMode) {
            'audio_priority' { $script:AudioMode01Pids }
            'performance'    { $script:PerfMode01Pids }
            default          { $script:FastMode01Pids }
        }
        $extEvery = switch ($script:BtCoexistMode) {
            'audio_priority' { 3 }
            'performance'    { 1 }
            default          { 2 }
        }
        $pidsToQuery = @($coreList)
        if (($script:PollCycleIndex % $extEvery) -eq 0) {
            $filteredExt = @($script:ExtMode01Pids | Where-Object { Test-PidAllowedForPolling $_ })
            if ($filteredExt.Count -gt 0) {
                $pidsToQuery += $filteredExt[($script:PollCycleIndex % $filteredExt.Count)]
            }
        }
        $queryAtrv = (($script:PollCycleIndex % 8) -eq 0)
        $queryDtc  = (($script:PollCycleIndex % 20) -eq 0)
    }

    $cycleHadValidCan = $false
    $cycleMissedPids = @()
    foreach ($p in $pidsToQuery) {
        if ($script:BtManualUnlocked -or ([DateTime]::UtcNow -lt $script:BtYieldUntilUtc)) { break }
        $r = Send-ElmReadOnly $Port $p 950
        $script:CachedRawMap[$p] = $r
        $parsedB = Parse-CanDataBytes $r
        $script:CachedBytesMap[$p] = $parsedB
        if ($parsedB.Count -gt 0) {
            $cycleHadValidCan = $true
            if ($script:PidMissMap.ContainsKey($p)) {
                $script:PidMissMap.Remove($p)
            }
        } elseif ($r -match 'NO\s*DATA|\?|STOPPED|ERROR|UNABLE') {
            $cycleMissedPids += $p
        }
        if ($GapMs -gt 0) { Start-Sleep -Milliseconds $GapMs }
    }
    # Only skip-blacklist individual PIDs when the ECU actually answered at least one PID this cycle.
    # While ignition is OFF (all PIDs return NO DATA / UNABLE TO CONNECT), never poison PidMissMap!
    if ($cycleHadValidCan -and $cycleMissedPids.Count -gt 0) {
        foreach ($mp in $cycleMissedPids) {
            $curM = if ($script:PidMissMap.ContainsKey($mp)) { $script:PidMissMap[$mp] } else { @{ Count = 0; SkipUntil = [DateTime]::MinValue } }
            $curM.Count++
            if ($curM.Count -ge 2) {
                $curM.SkipUntil = [DateTime]::UtcNow.AddSeconds(90)
                $curM.Count = 0
            }
            $script:PidMissMap[$mp] = $curM
        }
    }
    if (-not $script:BtManualUnlocked -and ([DateTime]::UtcNow -ge $script:BtYieldUntilUtc)) {
        if ($queryAtrv -or -not $script:CachedAtrv) {
            $script:CachedAtrv = Send-ElmReadOnly $Port 'ATRV' 950
            if ($GapMs -gt 0) { Start-Sleep -Milliseconds $GapMs }
        }
        if ($queryDtc) {
            $script:CachedM03 = Send-ElmReadOnly $Port '03' 1100
            if ($GapMs -gt 0) { Start-Sleep -Milliseconds $GapMs }
            $script:CachedM07 = Send-ElmReadOnly $Port '07' 1100
            if ($GapMs -gt 0) { Start-Sleep -Milliseconds $GapMs }
            try { $script:CachedM0A = Send-ElmReadOnly $Port '0A' 1100 } catch {}
            if ($GapMs -gt 0) { Start-Sleep -Milliseconds $GapMs }
            try { $script:CachedM02 = Send-ElmReadOnly $Port '0202' 1100 } catch {}
        }
    }

    $rawMap = $script:CachedRawMap
    $bytesMap = $script:CachedBytesMap
    $atrv = $script:CachedAtrv
    $m03  = $script:CachedM03
    $m07  = $script:CachedM07
    $m0A  = if ($script:CachedM0A) { $script:CachedM0A } else { '' }
    $m02  = if ($script:CachedM02) { $script:CachedM02 } else { '' }

    $b01 = $bytesMap['0101']; $b04 = $bytesMap['0104']
    $b05 = $bytesMap['0105']; $b06 = $bytesMap['0106']; $b07 = $bytesMap['0107']
    $b0B = $bytesMap['010B']; $b0C = $bytesMap['010C']; $b0D = $bytesMap['010D']
    $b0E = $bytesMap['010E']; $b0F = $bytesMap['010F']; $b11 = $bytesMap['0111']
    $b14 = $bytesMap['0114']; $b15 = $bytesMap['0115']; $b1F = $bytesMap['011F']
    $b21 = $bytesMap['0121']; $b23 = $bytesMap['0123']; $b2E = $bytesMap['012E']
    $b2F = $bytesMap['012F']; $b30 = $bytesMap['0130']; $b31 = $bytesMap['0131']
    $b33 = $bytesMap['0133']; $b3C = $bytesMap['013C']; $b42 = $bytesMap['0142']
    $b43 = $bytesMap['0143']; $b44 = $bytesMap['0144']; $b45 = $bytesMap['0145']
    $b46 = $bytesMap['0146']; $b47 = $bytesMap['0147']; $b49 = $bytesMap['0149']
    $b4A = $bytesMap['014A']; $b4C = $bytesMap['014C']; $b56 = $bytesMap['0156']

    $rpmVal = if ($b0C -and $b0C.Count -ge 2) { [Math]::Round((256 * $b0C[0] + $b0C[1]) / 4.0, 1) } else { 0 }
    $ecuAwake = (($b0C -and $b0C.Count -ge 2) -or ($b42 -and $b42.Count -ge 2) -or ($b05 -and $b05.Count -ge 1))
    $engineRunning = ($rpmVal -ge 50)
    $atrvVolt = 0.0
    if ($atrv -match '(\d+(?:\.\d+)?)\s*V') {
        try { $atrvVolt = [double]$Matches[1] } catch { $atrvVolt = 0.0 }
    }
    $voltVal = if ($b42 -and $b42.Count -ge 2) { [Math]::Round((256 * $b42[0] + $b42[1]) / 1000.0, 3) } else { [Math]::Round($atrvVolt, 3) }
    $fuelSysLabel = if ($engineRunning) { 'Closed loop (using O2 sensor)' } elseif ($ecuAwake) { 'Open loop — Engine Off' } else { 'Open loop — Engine/ECU Off' }

    $vinVal = if ($VehicleInfo -and $VehicleInfo.vin) { [string]$VehicleInfo.vin } else { 'AAVZZZ6RZHU112564' }
    $payload = [ordered]@{
        timestamp     = (Get-Date).ToUniversalTime().ToString('o')
        vin           = $vinVal
        vehicle       = $VehicleInfo
        readOnly      = $true
        ecuAwake      = $ecuAwake
        engineRunning = $engineRunning
        fuelSys1      = $fuelSysLabel
        atrv          = $atrv
        milOn      = if ($b01 -and $b01.Count -ge 1) { ($b01[0] -band 0x80) -ne 0 } else { $false }
        dtcCount   = if ($b01 -and $b01.Count -ge 1) { ($b01[0] -band 0x7F) } else { 0 }
        load       = if ($b04 -and $b04.Count -ge 1) { [Math]::Round($b04[0] * 100.0 / 255.0, 1) } else { 0 }
        coolant    = if ($b05 -and $b05.Count -ge 1) { $b05[0] - 40 } else { 0 }
        stft       = if ($b06 -and $b06.Count -ge 1) { [Math]::Round(($b06[0] - 128) * 100.0 / 128.0, 2) } else { 0 }
        ltft       = if ($b07 -and $b07.Count -ge 1) { [Math]::Round(($b07[0] - 128) * 100.0 / 128.0, 2) } else { 0 }
        map        = if ($b0B -and $b0B.Count -ge 1) { $b0B[0] } else { 0 }
        rpm        = $rpmVal
        spd        = if ($b0D -and $b0D.Count -ge 1) { $b0D[0] } else { 0 }
        timing     = if ($b0E -and $b0E.Count -ge 1) { [Math]::Round($b0E[0] / 2.0 - 64.0, 1) } else { 0 }
        iat        = if ($b0F -and $b0F.Count -ge 1) { $b0F[0] - 40 } else { 0 }
        thr        = if ($b11 -and $b11.Count -ge 1) { [Math]::Round($b11[0] * 100.0 / 255.0, 1) } else { 0 }
        o2s1       = if ($b14 -and $b14.Count -ge 1) { [Math]::Round($b14[0] / 200.0, 3) } else { 0 }
        o2s1Trim   = if ($b14 -and $b14.Count -ge 2 -and $b14[1] -ne 255) { [Math]::Round(($b14[1] - 128) * 100.0 / 128.0, 2) } else { 0 }
        o2s2       = if ($b15 -and $b15.Count -ge 1) { [Math]::Round($b15[0] / 200.0, 3) } else { 0 }
        runtime    = if ($b1F -and $b1F.Count -ge 2) { 256 * $b1F[0] + $b1F[1] } else { 0 }
        distMilOn  = if ($b21 -and $b21.Count -ge 2) { 256 * $b21[0] + $b21[1] } else { 0 }
        rail       = if ($b23 -and $b23.Count -ge 2) { [Math]::Round((10.0 * (256 * $b23[0] + $b23[1])) / 1000.0, 2) } else { 0 }
        evap       = if ($b2E -and $b2E.Count -ge 1) { [Math]::Round($b2E[0] * 100.0 / 255.0, 1) } else { 0 }
        fuel       = if ($b2F -and $b2F.Count -ge 1) { [Math]::Round($b2F[0] * 100.0 / 255.0, 1) } else { 0 }
        warmups    = if ($b30 -and $b30.Count -ge 1) { $b30[0] } else { 0 }
        distClear  = if ($b31 -and $b31.Count -ge 2) { 256 * $b31[0] + $b31[1] } else { 0 }
        baro       = if ($b33 -and $b33.Count -ge 1) { $b33[0] } else { 83 }
        cat        = if ($b3C -and $b3C.Count -ge 2) { [Math]::Round((256 * $b3C[0] + $b3C[1]) / 10.0 - 40.0, 1) } else { 0 }
        volt       = $voltVal
        absLoad    = if ($b43 -and $b43.Count -ge 2) { [Math]::Round((256 * $b43[0] + $b43[1]) * 100.0 / 255.0, 1) } else { 0 }
        lambda     = if ($b44 -and $b44.Count -ge 2) { [Math]::Round(2.0 / 65536.0 * (256 * $b44[0] + $b44[1]), 4) } else { 1.0 }
        relThr     = if ($b45 -and $b45.Count -ge 1) { [Math]::Round($b45[0] * 100.0 / 255.0, 1) } else { 0 }
        amb        = if ($b46 -and $b46.Count -ge 1) { $b46[0] - 40 } else { 0 }
        thrB       = if ($b47 -and $b47.Count -ge 1) { [Math]::Round($b47[0] * 100.0 / 255.0, 1) } else { 0 }
        pedalD     = if ($b49 -and $b49.Count -ge 1) { [Math]::Round($b49[0] * 100.0 / 255.0, 1) } else { 0 }
        pedalE     = if ($b4A -and $b4A.Count -ge 1) { [Math]::Round($b4A[0] * 100.0 / 255.0, 1) } else { 0 }
        actThr     = if ($b4C -and $b4C.Count -ge 1) { [Math]::Round($b4C[0] * 100.0 / 255.0, 1) } else { 0 }
        secO2Trim  = if ($b56 -and $b56.Count -ge 1) { [Math]::Round(($b56[0] - 128) * 100.0 / 128.0, 2) } else { 0 }
        mode03Raw  = $m03
        mode07Raw  = $m07
        mode0ARaw  = $m0A
        mode02Raw  = $m02
        mode01Raw  = $rawMap
        staticDump = $StaticSession
        btCoexist  = (Get-BtCoexistStatus -Port $Port -PortName $script:ComPort)
    }
    return $payload
}

function Invoke-CloudRequest {
    param(
        [System.Net.Http.HttpClient]$Client,
        [string]$Method,
        [string]$Url,
        [string]$JsonBody,
        [string]$Provider,
        [string]$ApiKey
    )
    if ($null -eq $Client -or -not $Url) { return $false }
    $httpMethod = switch ($Method.ToUpperInvariant()) {
        'PUT'   { [System.Net.Http.HttpMethod]::Put }
        'PATCH' { New-Object System.Net.Http.HttpMethod('PATCH') }
        default { [System.Net.Http.HttpMethod]::Post }
    }
    $reqMsg = New-Object System.Net.Http.HttpRequestMessage($httpMethod, $Url)
    $reqMsg.Content = New-Object System.Net.Http.StringContent($JsonBody, [System.Text.Encoding]::UTF8, 'application/json')
    if ($Provider -eq 'supabase') {
        $reqMsg.Headers.Add('Prefer', 'return=minimal')
        if ($ApiKey) {
            $reqMsg.Headers.Add('apikey', $ApiKey)
            $reqMsg.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $ApiKey)
        }
    } elseif ($Provider -eq 'webhook' -and $ApiKey) {
        $reqMsg.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $ApiKey)
    }
    $resp = $Client.SendAsync($reqMsg).GetAwaiter().GetResult()
    return $resp.IsSuccessStatusCode
}

$allMode01Pids = @(
    '0101','0103','0104','0105','0106','0107','010B','010C','010D','010E',
    '010F','0111','0113','0114','0115','011C','011F','0121','0123','012E',
    '012F','0130','0131','0133','013C','0141','0142','0143','0144','0145',
    '0146','0147','0149','014A','014C','0151','0156'
)

function Find-PairedBluetoothComPort {
    param([string]$PreferredPort = 'COM3')
    try {
        $avail = [System.IO.Ports.SerialPort]::GetPortNames()
        if ($avail -contains $PreferredPort) { return $PreferredPort }
        $btPorts = Get-CimInstance Win32_PnPEntity -Filter "Name LIKE '%Standard Serial over Bluetooth link%'" -ErrorAction SilentlyContinue |
            ForEach-Object {
                if ($_.Name -match '\((COM\d+)\)') {
                    [pscustomobject]@{ Port = $Matches[1]; Pnp = [string]$_.PNPDeviceID }
                }
            } | Where-Object { $_ -and ($avail -contains $_.Port) }
        $outgoing = $btPorts | Where-Object { $_.Pnp -match 'BTHENUM\\DEV_' -and $_.Pnp -notmatch '_00000000_' } | Select-Object -First 1
        if ($outgoing -and $outgoing.Port) { return $outgoing.Port }
        $anyBt = $btPorts | Select-Object -First 1
        if ($anyBt -and $anyBt.Port) { return $anyBt.Port }
    } catch {}
    return $PreferredPort
}

if (-not $PSBoundParameters.ContainsKey('ComPort')) {
    $detectedPort = Find-PairedBluetoothComPort -PreferredPort $ComPort
    if ($detectedPort -and $detectedPort -ne $ComPort) {
        Write-Host "[BT AUTO] Switched COM port from $ComPort to detected Bluetooth SPP port $detectedPort" -ForegroundColor Cyan
        $ComPort = $detectedPort
    }
}

$port = New-ObdSerialPortInstance -PortName $ComPort -PortBaud $BaudRate
$script:ConsecutiveEmptyElmCycles = 0

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$HttpPort/")

$httpClient = $null
try {
    $httpClient = New-Object System.Net.Http.HttpClient
    $httpClient.Timeout = [TimeSpan]::FromSeconds(4)
} catch {}
$cloudOfflineQueue = New-Object System.Collections.Generic.Queue[hashtable]
$lastPollSw = [System.Diagnostics.Stopwatch]::StartNew()
$lastCloudSw = [System.Diagnostics.Stopwatch]::StartNew()
$lastMetaSw = [System.Diagnostics.Stopwatch]::StartNew()
$lastLocalDiskSw = [System.Diagnostics.Stopwatch]::StartNew()
$script:DynamicRestMs = $PollIntervalMs
$latestPayload = $null
$cloudTxCount = 0
$script:ElmInitialized = $false
$script:EcuDiscovered = $false
$script:EcuOffCycles = 0
$script:StandbyLogged = $false
$script:CachedAti = ''
$script:CachedAtdp = ''

function Get-FallbackVehicleIdentity {
    param([string]$HistoryRoot)
    try {
        $idxPath = Join-Path $HistoryRoot 'vehicles_index.json'
        if (Test-Path $idxPath) {
            $idxObj = ConvertTo-PlainOrdered (Get-Content $idxPath -Raw | ConvertFrom-Json)
            if ($idxObj -and $idxObj['vehicles'] -and $idxObj['vehicles'].Count -gt 0) {
                $firstV = $idxObj['vehicles'][0]
                if ($firstV -and $firstV['vin']) {
                    return [ordered]@{
                        vin             = [string]$firstV['vin']
                        label           = if ($firstV['label']) { [string]$firstV['label'] } else { "Vehicle $($firstV['vin'])" }
                        engine          = [string]$firstV['engine']
                        ecuName         = [string]$firstV['ecuName']
                        partNumber      = [string]$firstV['partNumber']
                        softwareVersion = [string]$firstV['softwareVersion']
                        hardwarePart    = [string]$firstV['hardwarePart']
                        hardwareVersion = [string]$firstV['hardwareVersion']
                        asamDataset     = [string]$firstV['asamDataset']
                        asamVersion     = [string]$firstV['asamVersion']
                        calid           = [string]$firstV['calid']
                        cvn             = [string]$firstV['cvn']
                        protocol        = [string]$firstV['protocol']
                        adapter         = [ordered]@{ ATI = $script:CachedAti; ATDP = $script:CachedAtdp }
                    }
                }
            }
        }
    } catch {}
    return [ordered]@{
        vin             = 'AAVZZZ6RZHU112564'
        label           = 'VW Polo 1.2L TSI (Standby)'
        engine          = 'R4 1.2l TFS'
        ecuName         = 'ECM-EngineControl'
        partNumber      = '04E906027LH'
        softwareVersion = '3997'
        hardwarePart    = ''
        hardwareVersion = ''
        asamDataset     = ''
        asamVersion     = ''
        calid           = ''
        cvn             = ''
        protocol        = 'ISO 15765-4 CAN (11 bit ID, 500 kbaud)'
        adapter         = [ordered]@{ ATI = $script:CachedAti; ATDP = $script:CachedAtdp }
    }
}

function Initialize-BridgeElmAdapter {
    param([System.IO.Ports.SerialPort]$Port)
    $initGapMs = [Math]::Max(40, [Math]::Min(75, $script:CoexistGapMs))
    $null = Send-ElmReadOnly $Port 'ATZ' 4000
    Start-Sleep -Milliseconds $initGapMs
    foreach ($cmd in @('ATE0','ATL0','ATS1','ATH1','ATSP6')) {
        $null = Send-ElmReadOnly $Port $cmd 1500
        Start-Sleep -Milliseconds $initGapMs
    }
    try { $null = Send-ElmReadOnly $Port 'ATAT2' 1000 } catch {}
    Start-Sleep -Milliseconds $initGapMs
    try { $null = Send-ElmReadOnly $Port 'ATST16' 1000 } catch {}
    Start-Sleep -Milliseconds $initGapMs
    $script:CachedAti = Send-ElmReadOnly $Port 'ATI' 1500
    $script:CachedAtdp = Send-ElmReadOnly $Port 'ATDP' 1500
    $script:ElmInitialized = $true
}

function Invoke-BridgeEcuDiscovery {
    param(
        [System.IO.Ports.SerialPort]$Port,
        [hashtable]$StaticSession,
        [switch]$FullSweep
    )
    $initGapMs = [Math]::Max(40, [Math]::Min(75, $script:CoexistGapMs))
    # Temporarily enable headers/spaces for reliable ISO-TP VIN/bitmask parsing
    $null = Send-ElmReadOnly $Port 'ATS1' 1200
    Start-Sleep -Milliseconds $initGapMs
    $null = Send-ElmReadOnly $Port 'ATH1' 1200
    Start-Sleep -Milliseconds $initGapMs
    $null = Send-ElmReadOnly $Port 'ATSP6' 1200
    Start-Sleep -Milliseconds $initGapMs

    $m0100 = Send-ElmReadOnly $Port '0100' 2500
    Start-Sleep -Milliseconds $initGapMs
    $m0120 = Send-ElmReadOnly $Port '0120' 2000
    Start-Sleep -Milliseconds $initGapMs
    $m0140 = Send-ElmReadOnly $Port '0140' 2000
    Start-Sleep -Milliseconds $initGapMs

    $parsed00 = @(Parse-SupportedPidMask -BasePidHex '00' -RawResp $m0100)
    $parsed20 = @(Parse-SupportedPidMask -BasePidHex '20' -RawResp $m0120)
    $parsed40 = @(Parse-SupportedPidMask -BasePidHex '40' -RawResp $m0140)
    $ecuResponded = (($parsed00.Count + $parsed20.Count + $parsed40.Count) -gt 0)

    if ($ecuResponded) {
        $script:SupportedMode01Set.Clear()
        $script:PidMissMap.Clear()
        foreach ($sp in $parsed00) { $null = $script:SupportedMode01Set.Add($sp) }
        foreach ($sp in $parsed20) { $null = $script:SupportedMode01Set.Add($sp) }
        foreach ($sp in $parsed40) { $null = $script:SupportedMode01Set.Add($sp) }
    }

    $m03Init = ''
    $m0902Init = ''
    if ($ecuResponded) {
        $m03Init = Send-ElmReadOnly $Port '03' 2000
        $script:CachedM03 = $m03Init
        Start-Sleep -Milliseconds $initGapMs
        $m0902Init = Send-ElmReadOnly $Port '0902' 2500
        Start-Sleep -Milliseconds $initGapMs
    }

    $StaticSession['ATI']         = $script:CachedAti
    $StaticSession['AT1']         = ''
    $StaticSession['ATDP']        = $script:CachedAtdp
    $StaticSession['ATDPN']       = ''
    $StaticSession['Mode01_0100'] = $m0100
    $StaticSession['Mode01_0120'] = $m0120
    $StaticSession['Mode01_0140'] = $m0140
    if ($m03Init) { $StaticSession['Mode03'] = $m03Init }
    if (-not $StaticSession.ContainsKey('Mode06')) { $StaticSession['Mode06'] = [ordered]@{} }
    if (-not $StaticSession.ContainsKey('Mode09')) { $StaticSession['Mode09'] = [ordered]@{} }
    if ($m0902Init) { $StaticSession['Mode09']['0902'] = $m0902Init }
    if (-not $StaticSession.ContainsKey('Uds7E0')) { $StaticSession['Uds7E0'] = [ordered]@{} }

    $resolvedVehicle = $null
    if ($ecuResponded) {
        $quickVinRaw = Decode-IsoTpAscii -Bytes (Parse-IsoTpAllBytes $m0902Init) -SkipCount 3
        $quickVin = Get-SafeVinName -RawVin $quickVinRaw -FallbackPart ''
        $cachedProfPath = Join-Path (Join-Path $VehicleHistoryRoot $quickVin) 'vehicle_profile.json'
        $loadedCachedProfile = $null
        if (-not $FullSweep -and $quickVin -and (Test-Path $cachedProfPath)) {
            try {
                $loadedCachedProfile = ConvertTo-PlainOrdered (Get-Content $cachedProfPath -Raw | ConvertFrom-Json)
            } catch {}
        }

        if ($loadedCachedProfile -and $loadedCachedProfile['vin']) {
            $resolvedVehicle = [ordered]@{
                vin             = [string]$loadedCachedProfile['vin']
                label           = if ($loadedCachedProfile['label']) { [string]$loadedCachedProfile['label'] } else { "Vehicle $quickVin" }
                engine          = [string]$loadedCachedProfile['engine']
                ecuName         = [string]$loadedCachedProfile['ecuName']
                partNumber      = [string]$loadedCachedProfile['partNumber']
                softwareVersion = [string]$loadedCachedProfile['softwareVersion']
                hardwarePart    = [string]$loadedCachedProfile['hardwarePart']
                hardwareVersion = [string]$loadedCachedProfile['hardwareVersion']
                asamDataset     = [string]$loadedCachedProfile['asamDataset']
                asamVersion     = [string]$loadedCachedProfile['asamVersion']
                calid           = [string]$loadedCachedProfile['calid']
                cvn             = [string]$loadedCachedProfile['cvn']
                protocol        = "$($script:CachedAtdp)"
                adapter         = [ordered]@{ ATI = $script:CachedAti; ATDP = $script:CachedAtdp }
            }
            Write-Host "Fast cached VIN match ($($resolvedVehicle.vin)) — skipped 34 slow Mode 06/UDS queries to keep Bluetooth free for other devices." -ForegroundColor Green
        } else {
            Write-Host "New vehicle or -FullStartupSweep — running gently paced Mode 06/09/UDS discovery..." -ForegroundColor Cyan
            $sweepGapMs = [Math]::Max(55, $initGapMs)
            foreach ($m6 in @('0600','0620','0640','0660','0680','06A0','0601','0602','0621','0635','063D','0641','0642','06A2','06A3','06A4','06A5')) {
                $StaticSession.Mode06[$m6] = Send-ElmReadOnly $Port $m6 2200
                Start-Sleep -Milliseconds $sweepGapMs
            }
            foreach ($m9 in @('0900','0904','0906','0908','090A')) {
                $StaticSession.Mode09[$m9] = Send-ElmReadOnly $Port $m9 2500
                Start-Sleep -Milliseconds $sweepGapMs
            }
            $null = Send-ElmReadOnly $Port 'ATSH 7E0'
            $null = Send-ElmReadOnly $Port 'ATCRA 7E8'
            $null = Send-ElmReadOnly $Port 'ATFCSH 7E0'
            $null = Send-ElmReadOnly $Port 'ATFCSD 30 00 00'
            $null = Send-ElmReadOnly $Port 'ATFCSM 1'
            foreach ($did in @('F187','F189','F190','F191','F197','F19E','F1A2','F1A3')) {
                $StaticSession.Uds7E0[$did] = Send-ElmReadOnly $Port ("22" + $did) 1800
                Start-Sleep -Milliseconds $sweepGapMs
            }
            $null = Send-ElmReadOnly $Port 'ATFCSM 0'
            $null = Send-ElmReadOnly $Port 'ATD'
            $resolvedVehicle = Resolve-VehicleIdentity -StaticSession $StaticSession
        }
        $script:EcuDiscovered = $true
        $script:EcuOffCycles = 0
    }

    # Switch back to compact headerless/spaceless CAN frames (ATH0/ATS0/ATST14) to cut BT RF airtime by ~65%
    Invoke-FastElmInit -Port $Port
    return $resolvedVehicle
}

$staticSession = [ordered]@{
    ATI         = ''
    AT1         = ''
    ATDP        = ''
    ATDPN       = ''
    Mode01_0100 = ''
    Mode01_0120 = ''
    Mode01_0140 = ''
    Mode03      = ''
    Mode06      = [ordered]@{}
    Mode09      = [ordered]@{}
    Uds7E0      = [ordered]@{}
}
$ActiveVehicle = Get-FallbackVehicleIdentity -HistoryRoot $VehicleHistoryRoot

try {
    # Start local HTTP server FIRST so PulseOBD Studio auto-connects immediately even if vehicle ignition is OFF!
    $listener.Start()
    Write-Host "PulseOBD Bridge listening on http://localhost:$HttpPort/api/live" -ForegroundColor Green
    Write-Host "BT Coexistence API -> /api/bt-yield | /api/bt-unlock | /api/bt-resume | /api/bt-config" -ForegroundColor Green
    Write-Host "Project Folder Archive API -> http://localhost:$HttpPort/api/vehicles" -ForegroundColor Green
    Write-Host "Service Log API -> http://localhost:$HttpPort/api/service-log & /api/save-service" -ForegroundColor Green

    Write-Host "Checking paired $ComPort @ $BaudRate baud (Strictly Read-Only · Zero Re-Pairing · Auto-Wake on Ignition ON)..." -ForegroundColor Cyan
    try {
        $null = Open-ObdComPort -Port $port
        Initialize-BridgeElmAdapter -Port $port
        Write-Host "Performing gentle low-RF startup probe (supported PID bitmask + VIN)..." -ForegroundColor Cyan
        $discoveredV = Invoke-BridgeEcuDiscovery -Port $port -StaticSession $staticSession -FullSweep:$FullStartupSweep
        if ($discoveredV) {
            $ActiveVehicle = $discoveredV
            Initialize-CloudEndpointUrls -ActiveVin $ActiveVehicle.vin
            Write-Host "Identified Vehicle VIN: $($ActiveVehicle.vin) | $($ActiveVehicle.label) | Supported PIDs: $($script:SupportedMode01Set.Count) | Archive -> $VehicleHistoryRoot\$($ActiveVehicle.vin)" -ForegroundColor Cyan
        } else {
            Initialize-CloudEndpointUrls -ActiveVin $ActiveVehicle.vin
            Write-Host "[IGNITION STANDBY] Paired adapter on $ComPort is online, vehicle ignition is OFF — waiting automatically for ignition ON..." -ForegroundColor Yellow
        }

        # Initial lean core read (no 37-PID BT saturation burst unless -FullStartupSweep)
        $latestPayload = if ($FullStartupSweep -and $script:EcuDiscovered) {
            Read-AllLiveTelemetry -Port $port -PidList $allMode01Pids -StaticSession $staticSession -VehicleInfo $ActiveVehicle -GapMs $CoexistGapMs -FullSweep
        } else {
            Read-AllLiveTelemetry -Port $port -PidList $allMode01Pids -StaticSession $staticSession -VehicleInfo $ActiveVehicle -GapMs $CoexistGapMs
        }
        if ($ReleaseBetweenPolls) {
            Close-ObdComPort -Port $port
            Write-Host "Shared Release Mode active: $ComPort unlocked between bursts so other Bluetooth devices connect freely." -ForegroundColor Yellow
        }
        $lastPollSw.Restart()

        try {
            $startupEngineOn = ($latestPayload -and ($latestPayload.engineRunning -eq $true -or [double]$latestPayload.rpm -ge 50))
            if ($startupEngineOn) {
                Start-BridgeAutoTrip -VehicleInfo $ActiveVehicle -StartRpm ([double]$latestPayload.rpm)
                Save-BridgeFrameToProjectFolder -HistoryRoot $VehicleHistoryRoot -VehicleInfo $ActiveVehicle -SessionId $script:TripSessionId -SessionStartedAt $script:SessionStartedAt -Payload $latestPayload -ForceJsonFlush
            } elseif ($latestPayload) {
                $null = Upsert-ProjectVehicleFiles -HistoryRoot $VehicleHistoryRoot -VehicleInfo $ActiveVehicle -SessionId '' -SessionStartedAt '' -TransportLabel 'COM3 · ELM327 v2.1 (38400 8N1)' -FramesArray @() -LatestMetrics $latestPayload -StaticDump $latestPayload.staticDump -SourceTag 'com3_bridge'
                Write-Host "[AUTO-TRIP] Engine OFF at startup (RPM=$($latestPayload.rpm), ECU Awake=$($latestPayload.ecuAwake)) -> standing by until ignition & engine turn ON." -ForegroundColor Yellow
            }
        } catch {
            Write-Warning "Project folder archive note: $($_.Exception.Message)"
        }
    } catch {
        Close-ObdComPort -Port $port
        Initialize-CloudEndpointUrls -ActiveVin $ActiveVehicle.vin
        $script:StandbyLogged = $true
        Write-Host "[IGNITION STANDBY] $ComPort is currently sleeping (ignition OFF or out of range) — bridge stays running and will auto-activate the moment ignition turns ON!" -ForegroundColor Yellow
    }

    if ($EnableCloudStream -and $ResolvedCloudUrl) {
        Write-Host "Auto Cloud Relay ACTIVE [$CloudProvider] -> $ResolvedCloudUrl" -ForegroundColor Cyan
        if ($CloudProvider -eq 'firebase' -and $SaveCloudHistory) {
            Write-Host "Firebase Auto-Trip History Archive -> Armed (starts/stops automatically with engine RPM)" -ForegroundColor Cyan
        }
        Write-Host "Remote Watch URL -> PulseOBD_Studio.html?cloud=watch&provider=$CloudProvider&channel=$CloudChannel" -ForegroundColor Cyan
    }
    Write-Host "Press Ctrl+C to stop and cleanly unlock $ComPort." -ForegroundColor Yellow

    $ctxTask = $listener.GetContextAsync()

    while ($listener.IsListening) {
        # 1. Serve incoming local / Wi-Fi HTTP requests without blocking COM3/Cloud telemetry
        if ($ctxTask.IsCompleted) {
            $ctx = $ctxTask.Result
            $ctxTask = $listener.GetContextAsync()
            $req = $ctx.Request
            $res = $ctx.Response
            $res.Headers.Add('Access-Control-Allow-Origin', '*')
            $res.Headers.Add('Access-Control-Allow-Private-Network', 'true')
            $res.Headers.Add('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
            $res.Headers.Add('Access-Control-Allow-Headers', 'Content-Type')

            $reqPath = $req.Url.AbsolutePath
            $queryMap = @{}
            if ($req.Url.Query) {
                $qTrim = $req.Url.Query.TrimStart('?')
                foreach ($pair in ($qTrim -split '&')) {
                    if (-not $pair) { continue }
                    $kv = $pair -split '=', 2
                    $qk = [Uri]::UnescapeDataString($kv[0])
                    $qv = if ($kv.Count -gt 1) { [Uri]::UnescapeDataString($kv[1]) } else { '' }
                    $queryMap[$qk] = $qv
                }
            }

            if ($req.HttpMethod -eq 'OPTIONS') {
                $res.StatusCode = 204
            } elseif ($reqPath -eq '/api/live' -or $reqPath -eq '/api/snapshot') {
                if (-not $latestPayload -and $port.IsOpen -and -not $script:BtManualUnlocked -and ([DateTime]::UtcNow -ge $script:BtYieldUntilUtc)) {
                    try {
                        $latestPayload = Read-AllLiveTelemetry -Port $port -PidList $allMode01Pids -StaticSession $staticSession -VehicleInfo $ActiveVehicle -GapMs $CoexistGapMs
                    } catch {}
                }
                $btStatusNow = (Get-BtCoexistStatus -Port $port -PortName $ComPort)
                $includeFullDump = ($queryMap['full'] -eq '1')
                if ($latestPayload) {
                    $liveObj = [ordered]@{}
                    foreach ($k in $latestPayload.Keys) {
                        if (-not $includeFullDump -and ($k -eq 'mode01Raw' -or $k -eq 'staticDump')) { continue }
                        $liveObj[$k] = $latestPayload[$k]
                    }
                    $liveObj['btCoexist'] = $btStatusNow
                    $liveObj['tripActive'] = $script:TripActive
                    $liveObj['tripSessionId'] = $script:TripSessionId
                } else {
                    $liveObj = [ordered]@{ btCoexist = $btStatusNow; tripActive = $script:TripActive; tripSessionId = $script:TripSessionId }
                }
                $jsonBytes = $Utf8NoBom.GetBytes(($liveObj | ConvertTo-Json -Depth 6 -Compress))
                $res.ContentType = 'application/json; charset=utf-8'
                $res.OutputStream.Write($jsonBytes, 0, $jsonBytes.Length)
            } elseif ($reqPath -eq '/api/scan-dtcs') {
                if (-not $script:BtManualUnlocked -and ([DateTime]::UtcNow -ge $script:BtYieldUntilUtc)) {
                    try {
                        if (-not $port.IsOpen) {
                            $null = Open-ObdComPort -Port $port -FastReopen
                            Invoke-FastElmInit -Port $port
                        }
                        $script:CachedM03 = Send-ElmReadOnly $port '03' 1600
                        Start-Sleep -Milliseconds 45
                        $script:CachedM07 = Send-ElmReadOnly $port '07' 1600
                        Start-Sleep -Milliseconds 45
                        try { $script:CachedM0A = Send-ElmReadOnly $port '0A' 1500 } catch {}
                        Start-Sleep -Milliseconds 45
                        try { $script:CachedM02 = Send-ElmReadOnly $port '0202' 1500 } catch {}
                        if ($latestPayload) {
                            $latestPayload['mode03Raw'] = $script:CachedM03
                            $latestPayload['mode07Raw'] = $script:CachedM07
                            $latestPayload['mode0ARaw'] = $script:CachedM0A
                            $latestPayload['mode02Raw'] = $script:CachedM02
                        }
                    } catch {
                        Write-Warning "DTC scan note: $($_.Exception.Message)"
                    }
                }
                $dtcOut = [ordered]@{
                    ok        = $true
                    readOnly  = $true
                    timestamp = (Get-Date).ToUniversalTime().ToString('o')
                    vin       = if ($ActiveVehicle -and $ActiveVehicle.vin) { [string]$ActiveVehicle.vin } else { 'AAVZZZ6RZHU112564' }
                    mode03Raw = if ($script:CachedM03) { $script:CachedM03 } else { '' }
                    mode07Raw = if ($script:CachedM07) { $script:CachedM07 } else { '' }
                    mode0ARaw = if ($script:CachedM0A) { $script:CachedM0A } else { '' }
                    mode02Raw = if ($script:CachedM02) { $script:CachedM02 } else { '' }
                }
                $dtcBytes = $Utf8NoBom.GetBytes(($dtcOut | ConvertTo-Json -Depth 4 -Compress))
                $res.ContentType = 'application/json; charset=utf-8'
                $res.OutputStream.Write($dtcBytes, 0, $dtcBytes.Length)
            } elseif ($reqPath -eq '/api/bt-yield') {
                $durMs = 20000
                $doRelease = $true
                if ($queryMap['ms']) { try { $durMs = [Math]::Max(2000, [Math]::Min(180000, [int]$queryMap['ms'])) } catch {} }
                if ($queryMap['release'] -eq '0' -or $queryMap['release'] -eq 'false') { $doRelease = $false }
                if ($req.HttpMethod -eq 'POST') {
                    try {
                        $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                        $rawB = $sr.ReadToEnd()
                        $sr.Close()
                        if ($rawB) {
                            $bObj = $rawB | ConvertFrom-Json
                            if ($bObj.durationMs) { $durMs = [Math]::Max(2000, [Math]::Min(180000, [int]$bObj.durationMs)) }
                            if ($null -ne $bObj.releasePort) { $doRelease = [bool]$bObj.releasePort }
                        }
                    } catch {}
                }
                $script:BtManualUnlocked = $false
                $script:BtYieldReleasePort = $doRelease
                $script:BtYieldUntilUtc = [DateTime]::UtcNow.AddMilliseconds($durMs)
                if ($doRelease -and $port.IsOpen) {
                    Close-ObdComPort -Port $port
                    Write-Host "[BT COEXIST] Yielding RF & released $ComPort for $([Math]::Round($durMs/1000,1))s — pair/connect other BT devices now." -ForegroundColor Yellow
                } else {
                    Write-Host "[BT COEXIST] Paused $ComPort polling for $([Math]::Round($durMs/1000,1))s for BT coexistence." -ForegroundColor Yellow
                }
                $btStatus = (Get-BtCoexistStatus -Port $port -PortName $ComPort) | ConvertTo-Json
                $bBytes = $Utf8NoBom.GetBytes($btStatus)
                $res.ContentType = 'application/json; charset=utf-8'
                $res.OutputStream.Write($bBytes, 0, $bBytes.Length)
            } elseif ($reqPath -eq '/api/bt-unlock') {
                $script:BtManualUnlocked = $true
                $script:BtYieldUntilUtc = [DateTime]::MinValue
                Close-ObdComPort -Port $port
                Write-Host "[BT COEXIST] $ComPort manually unlocked/released for external Bluetooth devices. Call /api/bt-resume when ready." -ForegroundColor Yellow
                $btStatus = (Get-BtCoexistStatus -Port $port -PortName $ComPort) | ConvertTo-Json
                $bBytes = $Utf8NoBom.GetBytes($btStatus)
                $res.ContentType = 'application/json; charset=utf-8'
                $res.OutputStream.Write($bBytes, 0, $bBytes.Length)
            } elseif ($reqPath -eq '/api/bt-resume') {
                $script:BtManualUnlocked = $false
                $script:BtYieldUntilUtc = [DateTime]::MinValue
                $script:BtYieldReleasePort = $false
                if (-not $ReleaseBetweenPolls -and -not $port.IsOpen) {
                    try {
                        $null = Open-ObdComPort -Port $port -FastReopen
                        Invoke-FastElmInit -Port $port
                        Write-Host "[BT COEXIST] Reopened $ComPort cleanly — OBD polling resumed." -ForegroundColor Green
                    } catch {
                        Write-Warning "Resume $ComPort note: $($_.Exception.Message)"
                    }
                } else {
                    Write-Host "[BT COEXIST] OBD polling resumed immediately." -ForegroundColor Green
                }
                $lastPollSw.Restart()
                $btStatus = (Get-BtCoexistStatus -Port $port -PortName $ComPort) | ConvertTo-Json
                $bBytes = $Utf8NoBom.GetBytes($btStatus)
                $res.ContentType = 'application/json; charset=utf-8'
                $res.OutputStream.Write($bBytes, 0, $bBytes.Length)
            } elseif ($reqPath -eq '/api/bt-config') {
                if ($req.HttpMethod -eq 'POST') {
                    try {
                        $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                        $rawB = $sr.ReadToEnd()
                        $sr.Close()
                        if ($rawB) {
                            $cfgObj = $rawB | ConvertFrom-Json
                            if ($cfgObj.mode -and $cfgObj.mode -in @('coexist','audio_priority','shared_release','performance')) {
                                $script:BtCoexistMode = [string]$cfgObj.mode
                                switch ($script:BtCoexistMode) {
                                    'shared_release' {
                                        $script:ReleaseBetweenPolls = $true
                                        $script:CoexistGapMs = 60
                                        $script:PollIntervalMs = 3500
                                        $script:ReleaseRestMs = 3500
                                    }
                                    'audio_priority' {
                                        $script:ReleaseBetweenPolls = $false
                                        $script:CoexistGapMs = 85
                                        $script:PollIntervalMs = 2400
                                    }
                                    'performance' {
                                        $script:ReleaseBetweenPolls = $false
                                        $script:CoexistGapMs = 18
                                        $script:PollIntervalMs = 350
                                    }
                                    default {
                                        $script:ReleaseBetweenPolls = $false
                                        $script:CoexistGapMs = 60
                                        $script:PollIntervalMs = 1500
                                    }
                                }
                                $script:DynamicRestMs = $script:PollIntervalMs
                                if ($script:ReleaseBetweenPolls -and $port.IsOpen) {
                                    Close-ObdComPort -Port $port
                                } elseif (-not $script:ReleaseBetweenPolls -and -not $script:BtManualUnlocked -and -not $port.IsOpen) {
                                    try { $null = Open-ObdComPort -Port $port -FastReopen; Invoke-FastElmInit -Port $port } catch {}
                                }
                                Write-Host "[BT COEXIST] Profile switched to $BtCoexistMode (Gap ${CoexistGapMs}ms / Rest ${PollIntervalMs}ms / ReleaseBetween=$ReleaseBetweenPolls)" -ForegroundColor Cyan
                            }
                        }
                    } catch {}
                }
                $btStatus = (Get-BtCoexistStatus -Port $port -PortName $ComPort) | ConvertTo-Json
                $bBytes = $Utf8NoBom.GetBytes($btStatus)
                $res.ContentType = 'application/json; charset=utf-8'
                $res.OutputStream.Write($bBytes, 0, $bBytes.Length)
            } elseif ($reqPath -eq '/api/vehicles') {
                $idxFile = Join-Path $VehicleHistoryRoot 'vehicles_index.json'
                $outTxt = if (Test-Path $idxFile) { [System.IO.File]::ReadAllText($idxFile, $Utf8NoBom) } else { '{"version":1,"vehicles":[]}' }
                $vBytes = $Utf8NoBom.GetBytes($outTxt)
                $res.ContentType = 'application/json; charset=utf-8'
                $res.OutputStream.Write($vBytes, 0, $vBytes.Length)
            } elseif ($reqPath -eq '/api/vehicle-history') {
                $reqVin = if ($queryMap['vin']) { Get-SafeVinName -RawVin $queryMap['vin'] } elseif ($ActiveVehicle) { $ActiveVehicle.vin } else { 'AAVZZZ6RZHU112564' }
                $reqSess = $queryMap['session']
                $targetFile = if ($reqSess) {
                    $safeSess = ($reqSess -replace '[^A-Za-z0-9_.-]', '')
                    Join-Path (Join-Path (Join-Path $VehicleHistoryRoot $reqVin) 'sessions') "$safeSess.json"
                } else {
                    Join-Path (Join-Path $VehicleHistoryRoot $reqVin) 'vehicle_profile.json'
                }
                if (Test-Path $targetFile) {
                    $outTxt = [System.IO.File]::ReadAllText($targetFile, $Utf8NoBom)
                    $hBytes = $Utf8NoBom.GetBytes($outTxt)
                    $res.ContentType = 'application/json; charset=utf-8'
                    $res.OutputStream.Write($hBytes, 0, $hBytes.Length)
                } else {
                    $res.StatusCode = 404
                    $errBytes = $Utf8NoBom.GetBytes('{"error":"Not found"}')
                    $res.ContentType = 'application/json; charset=utf-8'
                    $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                }
            } elseif ($reqPath -eq '/api/save-history' -and $req.HttpMethod -eq 'POST') {
                try {
                    $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                    $rawBody = $sr.ReadToEnd()
                    $sr.Close()
                    $bodyObj = ConvertTo-PlainOrdered ($rawBody | ConvertFrom-Json)
                    $vInfo = if ($bodyObj['vehicle']) { $bodyObj['vehicle'] } else { [ordered]@{ vin = 'AAVZZZ6RZHU112564' } }
                    $sMeta = if ($bodyObj['session']) { $bodyObj['session'] } else { [ordered]@{} }
                    $sSamples = if ($bodyObj['samples']) { @($bodyObj['samples']) } else { @() }
                    $sId = if ($sMeta['id']) { [string]$sMeta['id'] } else { 'drv_' + (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') }
                    $sStart = if ($sMeta['startedAt']) { [string]$sMeta['startedAt'] } else { (Get-Date).ToUniversalTime().ToString('o') }
                    $sTrans = if ($sMeta['transport']) { [string]$sMeta['transport'] } else { 'Browser Client' }
                    $lastSample = if ($sSamples.Count -gt 0) { $sSamples[$sSamples.Count - 1] } else { $null }
                    $savedInfo = Upsert-ProjectVehicleFiles -HistoryRoot $VehicleHistoryRoot -VehicleInfo $vInfo -SessionId $sId -SessionStartedAt $sStart -TransportLabel $sTrans -FramesArray $sSamples -LatestMetrics $lastSample -StaticDump $bodyObj['staticDump'] -SourceTag 'studio_web'
                    $respJson = ($savedInfo | ConvertTo-Json -Depth 4)
                    $rBytes = $Utf8NoBom.GetBytes($respJson)
                    $res.ContentType = 'application/json; charset=utf-8'
                    $res.OutputStream.Write($rBytes, 0, $rBytes.Length)
                } catch {
                    $res.StatusCode = 400
                    $errJson = ([ordered]@{ error = $_.Exception.Message } | ConvertTo-Json)
                    $eBytes = $Utf8NoBom.GetBytes($errJson)
                    $res.ContentType = 'application/json; charset=utf-8'
                    $res.OutputStream.Write($eBytes, 0, $eBytes.Length)
                }
            } elseif ($reqPath -eq '/api/service-log') {
                $reqVin = if ($queryMap['vin']) { Get-SafeVinName -RawVin $queryMap['vin'] } elseif ($ActiveVehicle) { $ActiveVehicle.vin } else { 'AAVZZZ6RZHU112564' }
                $svcFile = Join-Path (Join-Path $VehicleHistoryRoot $reqVin) 'service_log.json'
                if (Test-Path $svcFile) {
                    $outTxt = [System.IO.File]::ReadAllText($svcFile, $Utf8NoBom)
                    $svBytes = $Utf8NoBom.GetBytes($outTxt)
                } else {
                    $emptyDoc = ([ordered]@{
                        version          = 1
                        vin              = $reqVin
                        vehicleLabel     = if ($ActiveVehicle -and $ActiveVehicle.vin -eq $reqVin) { $ActiveVehicle.label } else { "Vehicle $reqVin" }
                        updatedAt        = (Get-Date).ToUniversalTime().ToString('o')
                        latestOdometerKm = $null
                        records          = @()
                    } | ConvertTo-Json -Depth 4)
                    $svBytes = $Utf8NoBom.GetBytes($emptyDoc)
                }
                $res.ContentType = 'application/json; charset=utf-8'
                $res.OutputStream.Write($svBytes, 0, $svBytes.Length)
            } elseif ($reqPath -eq '/api/save-service' -and $req.HttpMethod -eq 'POST') {
                try {
                    $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                    $rawBody = $sr.ReadToEnd()
                    $sr.Close()
                    $parsedBody = $null
                    try {
                        $parsedBody = ($rawBody | ConvertFrom-Json)
                    } catch {
                        Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
                        $jsSer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
                        $jsSer.MaxJsonLength = 67108864
                        $parsedBody = $jsSer.DeserializeObject($rawBody)
                    }
                    $bodyObj = ConvertTo-PlainOrdered $parsedBody
                    $reqVin = Get-SafeVinName -RawVin ([string]$bodyObj['vin']) -FallbackPart ([string]$bodyObj['partNumber'])
                    $vinDir = Join-Path $VehicleHistoryRoot $reqVin
                    if (-not (Test-Path $vinDir)) {
                        $null = New-Item -ItemType Directory -Path $vinDir -Force
                    }
                    $svcFile = Join-Path $vinDir 'service_log.json'
                    $recordsArr = if ($bodyObj['records']) { @($bodyObj['records']) } else { @() }
                    $svcDoc = [ordered]@{
                        version          = 1
                        vin              = $reqVin
                        vehicleLabel     = if ($bodyObj['vehicleLabel']) { [string]$bodyObj['vehicleLabel'] } else { "Vehicle $reqVin" }
                        updatedAt        = (Get-Date).ToUniversalTime().ToString('o')
                        latestOdometerKm = $bodyObj['latestOdometerKm']
                        records          = $recordsArr
                    }
                    Write-JsonFileNoBom -FilePath $svcFile -DataObj $svcDoc -Depth 8
                    $respJson = ([ordered]@{
                        saved       = $true
                        vin         = $reqVin
                        path        = "vehicle_history/$reqVin/service_log.json"
                        recordCount = $recordsArr.Count
                    } | ConvertTo-Json -Depth 4)
                    $rBytes = $Utf8NoBom.GetBytes($respJson)
                    $res.ContentType = 'application/json; charset=utf-8'
                    $res.OutputStream.Write($rBytes, 0, $rBytes.Length)
                } catch {
                    $res.StatusCode = 400
                    $errJson = ([ordered]@{ error = $_.Exception.Message } | ConvertTo-Json)
                    $eBytes = $Utf8NoBom.GetBytes($errJson)
                    $res.ContentType = 'application/json; charset=utf-8'
                    $res.OutputStream.Write($eBytes, 0, $eBytes.Length)
                }
            } elseif ($reqPath.StartsWith('/vehicle_history/')) {
                $relPath = $reqPath.Substring('/vehicle_history/'.Length).TrimStart('/')
                $candidate = [System.IO.Path]::GetFullPath((Join-Path $VehicleHistoryRoot ($relPath -replace '/', [System.IO.Path]::DirectorySeparatorChar)))
                $rootFull = [System.IO.Path]::GetFullPath($VehicleHistoryRoot)
                if ($candidate.StartsWith($rootFull) -and (Test-Path $candidate) -and -not (Get-Item $candidate).PSIsContainer) {
                    $bytes = [System.IO.File]::ReadAllBytes($candidate)
                    $lowerCand = $candidate.ToLowerInvariant()
                    $res.ContentType = if ($lowerCand.EndsWith('.csv')) {
                        'text/csv; charset=utf-8'
                    } elseif ($lowerCand.EndsWith('.jpg') -or $lowerCand.EndsWith('.jpeg')) {
                        'image/jpeg'
                    } elseif ($lowerCand.EndsWith('.png')) {
                        'image/png'
                    } elseif ($lowerCand.EndsWith('.webp')) {
                        'image/webp'
                    } else {
                        'application/json; charset=utf-8'
                    }
                    $res.OutputStream.Write($bytes, 0, $bytes.Length)
                } else {
                    $res.StatusCode = 404
                    $errBytes = $Utf8NoBom.GetBytes('{"error":"Not found"}')
                    $res.ContentType = 'application/json; charset=utf-8'
                    $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                }
            } elseif ($reqPath -eq '/api/cloud-status') {
                $statusJson = [ordered]@{
                    provider     = $CloudProvider
                    channel      = $CloudChannel
                    vin          = $ActiveVehicle.vin
                    vehicleLabel = $ActiveVehicle.label
                    sessionId    = $script:TripSessionId
                    tripActive   = $script:TripActive
                    txCount      = $cloudTxCount
                    queuedCount  = $cloudOfflineQueue.Count
                    saveHistory  = $SaveCloudHistory
                    configured   = [bool]$ResolvedCloudUrl
                    archiveRoot  = $VehicleHistoryRoot
                    btCoexist    = (Get-BtCoexistStatus -Port $port -PortName $ComPort)
                } | ConvertTo-Json
                $sBytes = $Utf8NoBom.GetBytes($statusJson)
                $res.ContentType = 'application/json; charset=utf-8'
                $res.OutputStream.Write($sBytes, 0, $sBytes.Length)
            } else {
                $candidates = @(
                    (Join-Path $PSScriptRoot 'PulseOBD_Studio.html'),
                    (Join-Path $PSScriptRoot 'index.html'),
                    (Join-Path $ProjectRoot 'PulseOBD_Studio.html'),
                    (Join-Path $ProjectRoot 'index.html')
                )
                $htmlPath = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
                if ($htmlPath) {
                    $bytes = [System.IO.File]::ReadAllBytes($htmlPath)
                    $res.ContentType = 'text/html; charset=utf-8'
                    $res.OutputStream.Write($bytes, 0, $bytes.Length)
                } else {
                    $msg = $Utf8NoBom.GetBytes('PulseOBD Read-Only All-Variable COM3 + Project Folder Archive Bridge Running.')
                    $res.OutputStream.Write($msg, 0, $msg.Length)
                }
            }
            $res.Close()
        }

        # 2. Periodic autonomous COM3 poll + guaranteed RF idle rest + per-VIN Project Folder Archive + Auto Cloud TX
        $nowUtc = [DateTime]::UtcNow
        $inYield = ($nowUtc -lt $script:BtYieldUntilUtc)
        if (-not $inYield -and $script:BtYieldUntilUtc -ne [DateTime]::MinValue) {
            $script:BtYieldUntilUtc = [DateTime]::MinValue
            $script:BtYieldReleasePort = $false
            Write-Host "[BT COEXIST] Yield window ended — resuming $ComPort telemetry seamlessly." -ForegroundColor Green
        }
        $baseRestMs = if ($ReleaseBetweenPolls) { [Math]::Max(2000, $ReleaseRestMs) } else { $PollIntervalMs }
        $effectiveRestMs = [Math]::Max($baseRestMs, [int]$script:DynamicRestMs)

        if (-not $script:BtManualUnlocked -and -not $inYield -and ($lastPollSw.ElapsedMilliseconds -ge $effectiveRestMs)) {
            $polledOk = $false
            $burstSw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                if (-not $port.IsOpen) {
                    $null = Open-ObdComPort -Port $port -FastReopen
                    if (-not $script:ElmInitialized) {
                        Initialize-BridgeElmAdapter -Port $port
                    }
                    Invoke-FastElmInit -Port $port
                    if ($script:StandbyLogged) {
                        $script:StandbyLogged = $false
                        Write-Host "[IGNITION WATCH] $ComPort reconnected automatically — monitoring vehicle ignition..." -ForegroundColor Green
                    }
                }
                $latestPayload = Read-AllLiveTelemetry -Port $port -PidList $allMode01Pids -StaticSession $staticSession -VehicleInfo $ActiveVehicle -GapMs $CoexistGapMs
                if ($latestPayload -and -not $latestPayload.ecuAwake -and -not $latestPayload.atrv) {
                    $script:ConsecutiveEmptyElmCycles++
                    if ($script:ConsecutiveEmptyElmCycles -ge 3) {
                        throw 'COM port silent / RFCOMM link unresponsive (entering Ignition Standby)'
                    }
                } else {
                    $script:ConsecutiveEmptyElmCycles = 0
                }
                if ($latestPayload -and $latestPayload.ecuAwake) {
                    $script:EcuOffCycles = 0
                    if (-not $script:EcuDiscovered) {
                        Write-Host "[IGNITION ON] Vehicle ECU woke up — discovering VIN & supported Mode 01 PIDs automatically..." -ForegroundColor Green
                        $script:PidMissMap.Clear()
                        $discoveredNow = Invoke-BridgeEcuDiscovery -Port $port -StaticSession $staticSession
                        if ($discoveredNow) {
                            $ActiveVehicle = $discoveredNow
                            Initialize-CloudEndpointUrls -ActiveVin $ActiveVehicle.vin
                            Write-Host "[IGNITION ON] Active Vehicle VIN: $($ActiveVehicle.vin) | $($ActiveVehicle.label) | Supported PIDs: $($script:SupportedMode01Set.Count)" -ForegroundColor Cyan
                        }
                        # Refresh lean core telemetry immediately with the newly discovered vehicle & PID mask
                        $script:IdleOffCycles = 0
                        $latestPayload = Read-AllLiveTelemetry -Port $port -PidList $allMode01Pids -StaticSession $staticSession -VehicleInfo $ActiveVehicle -GapMs $CoexistGapMs
                    }
                } elseif ($latestPayload) {
                    $script:EcuOffCycles = [Math]::Min(20, $script:EcuOffCycles + 1)
                    if ($script:EcuOffCycles -ge 3 -and $script:EcuDiscovered) {
                        $script:EcuDiscovered = $false
                        Write-Host "[IGNITION STANDBY] Vehicle ignition turned OFF — standing by to auto-activate on next ignition ON." -ForegroundColor Yellow
                    }
                }
                $polledOk = $true
            } catch {
                if (-not $script:StandbyLogged) {
                    $script:StandbyLogged = $true
                    Write-Host "[IGNITION STANDBY] $ComPort sleeping/out of range ($($_.Exception.Message)) — waiting silently for vehicle ignition ON..." -ForegroundColor Yellow
                }
                $script:ConsecutiveEmptyElmCycles = 0
                Close-ObdComPort -Port $port
                $port = Reset-ObdSerialPort -Port $port
                $script:ElmInitialized = $false
                $script:EcuDiscovered = $false
            } finally {
                $burstSw.Stop()
                if ($ReleaseBetweenPolls -and $port.IsOpen) {
                    Close-ObdComPort -Port $port
                }
                $burstMs = [Math]::Max(30, [int]$burstSw.ElapsedMilliseconds)
                if ($polledOk -and $latestPayload) {
                    if ([double]$latestPayload.rpm -lt 50) {
                        $script:IdleOffCycles = [Math]::Min(10, $script:IdleOffCycles + 1)
                    } else {
                        $script:IdleOffCycles = 0
                    }
                }
                $dutyMult = switch ($script:BtCoexistMode) {
                    'audio_priority' { 7.0 }
                    'shared_release' { 5.0 }
                    'performance'    { 1.5 }
                    default          { 4.0 }
                }
                $backoffMs = if ($script:AvgElmRttMs -gt 300) { [Math]::Min(2200, [int](($script:AvgElmRttMs - 260) * 4)) } else { 0 }
                $dutyRestMs = [int][Math]::Round($burstMs * $dutyMult)
                $nextRest = [Math]::Max($baseRestMs, $dutyRestMs) + $backoffMs
                if (-not $polledOk) {
                    $nextRest = 3000
                } elseif ($script:IdleOffCycles -ge 2) {
                    $nextRest = [Math]::Max($nextRest, 3000)
                }
                $script:DynamicRestMs = [Math]::Min(5000, $nextRest)
                $script:LastRfDutyPct = [Math]::Max(1, [Math]::Min(99, [int][Math]::Round(($burstMs / [double]($burstMs + $script:DynamicRestMs)) * 100.0)))
                # Restart rest timer AFTER poll completes so Windows Bluetooth enters Sniff Mode and stays free for other BT & Wi-Fi devices!
                $lastPollSw.Restart()
            }

            if ($polledOk -and $latestPayload) {
                $isEngineRunningNow = ($latestPayload.engineRunning -eq $true -or [double]$latestPayload.rpm -ge 50)
                if ($isEngineRunningNow) {
                    if ($script:EngineStoppedSw.IsRunning) {
                        $script:EngineStoppedSw.Reset()
                        Write-Host "[AUTO-TRIP] Engine resumed ($([Math]::Round([double]$latestPayload.rpm)) RPM) -> continuing trip $($script:TripSessionId)" -ForegroundColor Green
                    }
                    if (-not $script:TripActive) {
                        Start-BridgeAutoTrip -VehicleInfo $ActiveVehicle -StartRpm ([double]$latestPayload.rpm)
                    }
                } else {
                    if ($script:TripActive) {
                        if (-not $script:EngineStoppedSw.IsRunning) {
                            $script:EngineStoppedSw.Restart()
                            Write-Host "[AUTO-TRIP] Engine stopped (RPM=$($latestPayload.rpm)) -> confirming trip end in $([Math]::Round($script:EngineStopConfirmMs / 1000.0))s..." -ForegroundColor Yellow
                        } elseif ($script:EngineStoppedSw.ElapsedMilliseconds -ge $script:EngineStopConfirmMs) {
                            Stop-BridgeAutoTrip -HistoryRoot $VehicleHistoryRoot -VehicleInfo $ActiveVehicle -Reason 'engine_off' -HttpClient $httpClient -StaticDump $staticSession
                        }
                    }
                }
            }

            if ($polledOk -and $SaveLocalJson -and $latestPayload) {
                if ($lastLocalDiskSw.ElapsedMilliseconds -ge 5000) {
                    $lastLocalDiskSw.Restart()
                    try {
                        $diagDir = Join-Path $ProjectRoot 'diagnostics'
                        if (-not (Test-Path $diagDir)) { $diagDir = $PSScriptRoot }
                        $outJsonPath = Join-Path $diagDir 'live_telemetry_latest.json'
                        $leanDiskObj = [ordered]@{}
                        foreach ($dk in $latestPayload.Keys) {
                            if ($dk -eq 'mode01Raw' -or $dk -eq 'staticDump') { continue }
                            $leanDiskObj[$dk] = $latestPayload[$dk]
                        }
                        [System.IO.File]::WriteAllText($outJsonPath, ($leanDiskObj | ConvertTo-Json -Depth 6 -Compress), $Utf8NoBom)
                    } catch {}
                }
                if ($script:TripActive -and $script:TripSessionId) {
                    try {
                        Save-BridgeFrameToProjectFolder -HistoryRoot $VehicleHistoryRoot -VehicleInfo $ActiveVehicle -SessionId $script:TripSessionId -SessionStartedAt $script:SessionStartedAt -Payload $latestPayload
                    } catch {}
                }
            }

            if ($polledOk -and $latestPayload -and $EnableCloudStream -and $ResolvedCloudUrl -and $lastCloudSw.ElapsedMilliseconds -ge $CloudIntervalMs) {
                $lastCloudSw.Restart()
                if ($script:TripActive) { $script:SessionFrameCount++ }
                $metricsObj = [ordered]@{
                    rpm        = $latestPayload.rpm
                    spd        = $latestPayload.spd
                    load       = $latestPayload.load
                    absLoad    = $latestPayload.absLoad
                    coolant    = $latestPayload.coolant
                    iat        = $latestPayload.iat
                    amb        = $latestPayload.amb
                    cat        = $latestPayload.cat
                    stft       = $latestPayload.stft
                    ltft       = $latestPayload.ltft
                    secO2Trim  = $latestPayload.secO2Trim
                    map        = $latestPayload.map
                    baro       = $latestPayload.baro
                    rail       = $latestPayload.rail
                    timing     = $latestPayload.timing
                    thr        = $latestPayload.thr
                    thrB       = $latestPayload.thrB
                    relThr     = $latestPayload.relThr
                    actThr     = $latestPayload.actThr
                    pedalD     = $latestPayload.pedalD
                    pedalE     = $latestPayload.pedalE
                    o2s1       = $latestPayload.o2s1
                    o2s1Trim   = $latestPayload.o2s1Trim
                    o2s2       = $latestPayload.o2s2
                    lambda     = $latestPayload.lambda
                    fuel       = $latestPayload.fuel
                    evap       = $latestPayload.evap
                    volt       = $latestPayload.volt
                    runtime    = $latestPayload.runtime
                    distMilOn  = $latestPayload.distMilOn
                    warmups    = $latestPayload.warmups
                    distClear  = $latestPayload.distClear
                    milOn         = $latestPayload.milOn
                    dtcCount      = $latestPayload.dtcCount
                    engineRunning = $latestPayload.engineRunning
                    ecuAwake      = $latestPayload.ecuAwake
                    fuelSys1      = $latestPayload.fuelSys1
                    atrv          = $latestPayload.atrv
                }

                $packetObj = [ordered]@{
                    v             = 3
                    ts            = $latestPayload.timestamp
                    sessionId     = $script:TripSessionId
                    tripActive    = $script:TripActive
                    vin           = $ActiveVehicle.vin
                    vehicle       = $ActiveVehicle
                    src           = 'com3_bridge'
                    variableCount = 124
                    metrics       = $metricsObj
                }
                if ($CloudProvider -ne 'ntfy') {
                    if (($cloudTxCount % 10) -eq 0) {
                        $packetObj['mode01Raw'] = $latestPayload.mode01Raw
                    }
                    if (($cloudTxCount % 60) -eq 0) {
                        $packetObj['staticDump'] = $latestPayload.staticDump
                    }
                }

                $wireObj = if ($CloudProvider -eq 'supabase') {
                    [ordered]@{
                        channel_id = $CloudChannel
                        vin        = $ActiveVehicle.vin
                        payload    = $packetObj
                    }
                } else {
                    $packetObj
                }

                $cloudPacket = ($wireObj | ConvertTo-Json -Depth 7 -Compress)
                $shouldArchiveCloudTrip = ($CloudProvider -eq 'firebase' -and $SaveCloudHistory -and $script:TripActive -and $script:TripSessionId -and $script:FirebaseHistoryFramesUrl)
                $historyJson = ''
                if ($shouldArchiveCloudTrip) {
                    $historyJson = ([ordered]@{
                        ts        = $latestPayload.timestamp
                        src       = 'com3_bridge'
                        rpm       = $latestPayload.rpm
                        spd       = $latestPayload.spd
                        load      = $latestPayload.load
                        coolant   = $latestPayload.coolant
                        iat       = $latestPayload.iat
                        cat       = $latestPayload.cat
                        map       = $latestPayload.map
                        rail      = $latestPayload.rail
                        stft      = $latestPayload.stft
                        ltft      = $latestPayload.ltft
                        lambda    = $latestPayload.lambda
                        thr       = $latestPayload.thr
                        pedalD    = $latestPayload.pedalD
                        fuel      = $latestPayload.fuel
                        volt      = $latestPayload.volt
                    } | ConvertTo-Json -Compress)
                }

                try {
                    while ($cloudOfflineQueue.Count -gt 0) {
                        $qItem = $cloudOfflineQueue.Peek()
                        if (Invoke-CloudRequest -Client $httpClient -Method $qItem.Method -Url $qItem.Url -JsonBody $qItem.Body -Provider $CloudProvider -ApiKey $CloudApiKey) {
                            $null = $cloudOfflineQueue.Dequeue()
                        } else {
                            break
                        }
                    }

                    $okLive = Invoke-CloudRequest -Client $httpClient -Method $ResolvedCloudMethod -Url $ResolvedCloudUrl -JsonBody $cloudPacket -Provider $CloudProvider -ApiKey $CloudApiKey
                    if ($okLive) {
                        if ($shouldArchiveCloudTrip) {
                            $okHist = Invoke-CloudRequest -Client $httpClient -Method 'POST' -Url $script:FirebaseHistoryFramesUrl -JsonBody $historyJson -Provider $CloudProvider -ApiKey $CloudApiKey
                            if (-not $okHist -and $cloudOfflineQueue.Count -lt 250) {
                                $cloudOfflineQueue.Enqueue(@{ Method = 'POST'; Url = $script:FirebaseHistoryFramesUrl; Body = $historyJson })
                            }
                            if ($lastMetaSw.ElapsedMilliseconds -ge 12000 -and $script:FirebaseHistoryMetaUrl) {
                                $lastMetaSw.Restart()
                                $metaBody = ([ordered]@{
                                    id          = $script:TripSessionId
                                    vin         = $ActiveVehicle.vin
                                    transport   = 'com3_bridge'
                                    startedAt   = $script:SessionStartedAt
                                    updatedAt   = $latestPayload.timestamp
                                    status      = 'recording'
                                    sampleCount = $script:SessionFrameCount
                                    lastRpm     = $latestPayload.rpm
                                    lastSpd     = $latestPayload.spd
                                    lastCoolant = $latestPayload.coolant
                                } | ConvertTo-Json -Compress)
                                $null = Invoke-CloudRequest -Client $httpClient -Method 'PATCH' -Url $script:FirebaseHistoryMetaUrl -JsonBody $metaBody -Provider $CloudProvider -ApiKey $CloudApiKey
                            }
                        }
                        $cloudTxCount++
                        Write-Host "[CLOUD TX #$cloudTxCount -> $CloudProvider] RPM=$($latestPayload.rpm) SPD=$($latestPayload.spd) km/h COOL=$($latestPayload.coolant)C RAIL=$($latestPayload.rail) MPa" -ForegroundColor DarkCyan
                    } else {
                        if ($cloudOfflineQueue.Count -lt 250) {
                            $cloudOfflineQueue.Enqueue(@{ Method = $ResolvedCloudMethod; Url = $ResolvedCloudUrl; Body = $cloudPacket })
                            if ($shouldArchiveCloudTrip) {
                                $cloudOfflineQueue.Enqueue(@{ Method = 'POST'; Url = $script:FirebaseHistoryFramesUrl; Body = $historyJson })
                            }
                        }
                        Write-Warning "Cloud TX queued offline ($($cloudOfflineQueue.Count) buffered)"
                    }
                } catch {
                    if ($cloudOfflineQueue.Count -lt 250) {
                        $cloudOfflineQueue.Enqueue(@{ Method = $ResolvedCloudMethod; Url = $ResolvedCloudUrl; Body = $cloudPacket })
                        if ($shouldArchiveCloudTrip) {
                            $cloudOfflineQueue.Enqueue(@{ Method = 'POST'; Url = $script:FirebaseHistoryFramesUrl; Body = $historyJson })
                        }
                    }
                    Write-Host "[CLOUD QUEUE] Offline dead-zone ($($cloudOfflineQueue.Count) buffered)" -ForegroundColor DarkYellow
                }
            }
        }

        Start-Sleep -Milliseconds 35
    }
} finally {
    if ($SaveLocalJson -and $ActiveVehicle -and $script:TripActive -and $script:SessionFrames.Count -gt 0) {
        try {
            Stop-BridgeAutoTrip -HistoryRoot $VehicleHistoryRoot -VehicleInfo $ActiveVehicle -Reason 'bridge_shutdown' -HttpClient $httpClient -StaticDump $staticSession
        } catch {}
    }
    if ($null -ne $httpClient) { $httpClient.Dispose() }
    if ($listener.IsListening) { $listener.Stop() }
    if ($port.IsOpen) {
        try { $null = Send-ElmReadOnly $port 'ATD' 1000 } catch {}
        $port.Close()
        Write-Host "Closed $ComPort cleanly." -ForegroundColor Green
    }
    $port.Dispose()
}
