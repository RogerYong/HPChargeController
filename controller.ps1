param([switch]$EnableControl,[switch]$SelfTest)
$ErrorActionPreference='Stop'
function Get-Policy([int]$Percent,[string]$Previous) {
    if ($Percent -lt 0 -or $Percent -gt 100) { throw 'Invalid battery percent' }
    if ($Percent -ge 80) { return 'Inhibit' }
    if ($Percent -lt 50) { return 'Auto' }
    return $Previous
}
if ($SelfTest) {
    $cases=@(@(80,'Auto','Inhibit'),@(79,'Auto','Auto'),@(50,'Inhibit','Inhibit'),@(49,'Inhibit','Auto'),@(50,'Auto','Auto'),@(79,'Inhibit','Inhibit'),@(100,'Auto','Inhibit'),@(0,'Inhibit','Auto'))
    foreach($c in $cases){ if ((Get-Policy $c[0] $c[1]) -ne $c[2]) { throw "Policy failed: $c" } }
    $p='Auto'; $sequence=@(79,80,79,50,49,50,80); $expected=@('Auto','Inhibit','Inhibit','Inhibit','Auto','Auto','Inhibit')
    for($i=0;$i -lt $sequence.Count;$i++){ $p=Get-Policy $sequence[$i] $p; if($p -ne $expected[$i]){throw 'Hysteresis sequence failed'} }
    Write-Output 'PASS: 8 boundary cases and 7-step hysteresis sequence. No hardware queried or written.'
    return
}
if (!$EnableControl) { throw 'Control disabled by default. Install only after the swollen battery is replaced/handled and safe operation confirmed.' }
$dataDir=Join-Path $env:ProgramData 'HPChargeController'
if (!(Test-Path $dataDir)) { throw 'Use the administrator installer first.' }
function Log($Kind,$Data) {
    $log=Join-Path $dataDir ('controller-'+(Get-Date -Format 'yyyyMMdd')+'.jsonl')
    [ordered]@{Time=(Get-Date).ToString('o');Kind=$Kind;Data=$Data} | ConvertTo-Json -Depth 6 -Compress | Add-Content -LiteralPath $log -Encoding UTF8
}
$stateFile=Join-Path $dataDir 'state.json'
$mutex=New-Object Threading.Mutex($false,'Global\HPChargeController83A9')
$owned=$false
try {
    try { $owned=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned=$true }
    if(!$owned){return}
    $board=Get-CimInstance Win32_BaseBoard
    $bios=Get-CimInstance Win32_BIOS
    if($board.Manufacturer -ne 'HP' -or $board.Product -ne '83A9' -or $bios.SMBIOSBIOSVersion -ne 'F.32'){throw 'Firmware mismatch; control disabled.'}
    $desired=$null
    if(Test-Path $stateFile){
        $saved=Get-Content $stateFile -Raw | ConvertFrom-Json
        if($saved.Policy -notin @('Auto','Inhibit')){throw 'Invalid saved policy; inspect state.json'}
        $desired=$saved.Policy
    }
    function HP([uint32]$Command,[byte[]]$Payload) {
        $inputData=New-CimInstance -Namespace root/wmi -ClassName hpqBDataIn -ClientOnly -Property @{
            Sign=[byte[]](0x53,0x45,0x43,0x55);Command=$Command;CommandType=[uint32]43;Size=[uint32]4;hpqBData=$Payload
        }
        $r=Invoke-CimMethod -InputObject $script:bridge -MethodName hpqBIOSInt4 -Arguments @{InData=$inputData}
        if(!$r.ReturnValue -or $null -eq $r.OutData.rwReturnCode -or $r.OutData.rwReturnCode -ne 0 -or [Text.Encoding]::ASCII.GetString([byte[]]$r.OutData.Sign) -ne 'PASS'){throw 'HP WMI request failed; no automatic write retry'}
        if($Command -eq 1){
            if(@($r.OutData.Data).Count -lt 4){throw 'Invalid HP status payload'}
            return [int]$r.OutData.Data[0]
        }
    }
    Log 'Start' @{Policy=$desired;StopAt=80;ResumeBelow=50;PollSeconds=30}
    $readErrors=0
    while($true){
        try {
            $bridges=@(Get-CimInstance -Namespace root/wmi -ClassName hpqBIntM | Where-Object Active)
            $b=@(Get-CimInstance Win32_Battery)
            $s=@(Get-CimInstance -Namespace root/wmi -ClassName BatteryStatus | Where-Object Active)
            if($bridges.Count -ne 1 -or $b.Count -ne 1 -or $s.Count -ne 1){throw 'Ambiguous or unavailable battery/WMI instance'}
            $script:bridge=$bridges[0]
            if($null -eq $b[0].EstimatedChargeRemaining){throw 'Missing battery percentage'}
            $pct=[int]$b[0].EstimatedChargeRemaining
            if($pct -lt 0 -or $pct -gt 100){throw 'Invalid battery percentage'}
            $mode=HP 1 ([byte[]](0,0,0,0))
            if($mode -notin 0,1,2,3,4,5,6){throw "Unknown firmware mode: $mode"}
            $readErrors=0
        } catch {
            Log 'ReadError' $_.Exception.Message
            $readErrors++
            if($readErrors -ge 10){throw 'Ten consecutive read failures; stopped without changing charge policy.'}
            Start-Sleep -Seconds 30
            continue
        }
        if(!$desired){$desired=if($mode -in 4,5,6){'Inhibit'}else{'Auto'}}
        $desired=Get-Policy $pct $desired
        # Persist hysteresis before issuing any write, including across reboot.
        @{Policy=$desired;Updated=(Get-Date).ToString('o')} | ConvertTo-Json | Set-Content ($stateFile+'.tmp') -Encoding UTF8
        Move-Item -LiteralPath ($stateFile+'.tmp') -Destination $stateFile -Force
        Log 'Sample' @{Percent=$pct;Mode=$mode;Policy=$desired;AC=$s[0].PowerOnline;Charging=$s[0].Charging;RemainingCapacity=$s[0].RemainingCapacity;Voltage=$s[0].Voltage}
        # No writes on battery power. Reconcile saved policy on reconnection.
        if($s[0].PowerOnline){
            $needWrite=if($desired -eq 'Inhibit'){$mode -notin 4,5,6}else{$mode -in 2,4,5,6}
            if($needWrite){
                $payload=if($desired -eq 'Inhibit'){[byte[]](0,5,0,0)}else{[byte[]](0,0,0,0)}
                Log 'WriteIntent' @{Policy=$desired;Payload=$payload;Percent=$pct}
                HP 2 $payload
                $verified=$false
                for($i=0;$i -lt 3;$i++){
                    Start-Sleep -Seconds 5
                    $after=HP 1 ([byte[]](0,0,0,0))
                    Log 'Readback' @{Policy=$desired;Mode=$after}
                    if(($desired -eq 'Inhibit' -and $after -in 4,5,6) -or ($desired -eq 'Auto' -and $after -in 0,1,3)){$verified=$true;break}
                }
                if(!$verified){throw 'Write did not produce expected firmware state; stopped without retries or automatic restore.'}
            }
        }
        Start-Sleep -Seconds 30
    }
} catch {
    Log 'Fatal' $_.Exception.Message
    exit 1
} finally {
    if($owned){$mutex.ReleaseMutex()}
    $mutex.Dispose()
}
