[CmdletBinding(SupportsShouldProcess=$true, ConfirmImpact='Medium')]
param(
    [ValidateSet('Status','Inhibit','Restore')][string]$Action='Status',
    [switch]$BatterySafe,
    [ValidateRange(0,300)][int]$ObserveSeconds=60
)
$ErrorActionPreference='Stop'
$dir=Join-Path $PSScriptRoot 'charge-tests'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$log=Join-Path $dir ((Get-Date -Format 'yyyyMMdd-HHmmss-fff')+'-'+$Action+'.jsonl')
function Save-Record($kind,$data) {
    [ordered]@{Time=(Get-Date).ToString('o');Kind=$kind;Data=$data} | ConvertTo-Json -Depth 8 -Compress | Add-Content -LiteralPath $log -Encoding UTF8
}
function Query-HP([uint32]$command,[byte[]]$payload) {
    $inputData=New-CimInstance -Namespace root/wmi -ClassName hpqBDataIn -ClientOnly -Property @{
        Sign=[byte[]](0x53,0x45,0x43,0x55);Command=$command;CommandType=[uint32]0x2B;Size=[uint32]4;hpqBData=$payload
    }
    $reply=Invoke-CimMethod -InputObject $script:bridge -MethodName hpqBIOSInt4 -Arguments @{InData=$inputData}
    Save-Record 'WMI' ([ordered]@{Command=$command;CommandType=43;Payload=$payload;ReturnValue=$reply.ReturnValue;Code=$reply.OutData.rwReturnCode;Sign=$reply.OutData.Sign;Data=$reply.OutData.Data})
    if ($null -eq $reply.OutData -or $null -eq $reply.OutData.rwReturnCode -or !$reply.ReturnValue -or $reply.OutData.rwReturnCode -ne 0 -or [Text.Encoding]::ASCII.GetString([byte[]]$reply.OutData.Sign) -ne 'PASS') {
        throw 'HP firmware did not acknowledge this request. No automatic retry or fallback write.'
    }
    if ($command -eq 1) {
        if (@($reply.OutData.Data).Count -lt 4) { throw 'Short firmware status response.' }
        return [int]$reply.OutData.Data[0]
    }
}
function Sample {
    $mode=Query-HP 1 ([byte[]](0,0,0,0))
    $battery=@(Get-CimInstance -Namespace root/wmi -ClassName BatteryStatus | Where-Object Active)
    if ($battery.Count -ne 1) { throw 'Expected exactly one active battery telemetry instance.' }
    $st=$battery[0]
    $pct=@(Get-CimInstance Win32_Battery)
    $row=[pscustomobject]@{Time=(Get-Date).ToString('o');Mode=$mode;Percent=if($pct.Count -eq 1){$pct[0].EstimatedChargeRemaining}else{$null};AC=$st.PowerOnline;Charging=$st.Charging;Discharging=$st.Discharging;ChargeRate=$st.ChargeRate;DischargeRate=$st.DischargeRate;Voltage=$st.Voltage;RemainingCapacity=$st.RemainingCapacity;Critical=$st.Critical}
    Save-Record 'Sample' $row
    Write-Host ($row | ConvertTo-Json -Compress)
    return $row
}
try {
    if (!(New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run in Administrator PowerShell.' }
    $board=Get-CimInstance Win32_BaseBoard
    $bios=Get-CimInstance Win32_BIOS
    if ($board.Product -ne '83A9' -or $bios.SMBIOSBIOSVersion -ne 'F.32') { throw 'This candidate is restricted to the audited HP 83A9 / F.32 firmware.' }
    $bridges=@(Get-CimInstance -Namespace root/wmi -ClassName hpqBIntM | Where-Object Active)
    if ($bridges.Count -ne 1) { throw 'Expected exactly one active HP WMI instance.' }
    $script:bridge=$bridges[0]
    $before=Sample
    if ($Action -ne 'Status') {
        if (!$BatterySafe) { throw 'Writes require -BatterySafe: confirm the swollen battery has been replaced/handled and the installed battery is suitable for testing. This flag is not a safety check.' }
        if ($Action -eq 'Inhibit') {
            if (!$before.AC -or !$before.Charging -or $before.Critical -or $null -eq $before.Percent -or $before.Percent -ge 95 -or $before.Percent -lt 20) { throw 'Inhibit test requires AC, active charging, noncritical battery, and 20-94% charge. Do not deliberately discharge a swollen battery.' }
            if ($before.Mode -ne 1 -and $before.Mode -ne 3) { throw 'Firmware and Windows do not both report a charging baseline; investigate before writing.' }
            $payload=[byte[]](0,5,0,0)
        } else {
            # Restore deliberately does not require active charging or AC.
            $payload=[byte[]](0,0,0,0)
        }
        if (!$PSCmdlet.ShouldProcess('HP WMI type 0x2B', "$Action candidate mode; real hardware effect unverified")) { return }
        Save-Record 'WriteIntent' @{Action=$Action;Payload=$payload}
        Query-HP 2 $payload
        Write-Host 'Firmware acknowledged request. This does NOT prove the physical effect.'
    }
    $timer=[Diagnostics.Stopwatch]::StartNew()
    do {
        $null=Sample
        if ($timer.Elapsed.TotalSeconds -ge $ObserveSeconds) { break }
        Start-Sleep -Seconds 5
    } while ($true)
} catch {
    Save-Record 'Error' $_.Exception.Message
    Write-Warning 'No automatic restore/retry is performed. If a write already occurred, its state may persist. Keep this log; do not assume reboot restores charging.'
    throw
} finally {
    Write-Host "Log: $log"
}
