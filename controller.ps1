param([switch]$EnableControl,[switch]$SelfTest)
$ErrorActionPreference='Stop'
function Get-Policy([int]$Percent,[string]$Previous) {
    if ($Percent -lt 0 -or $Percent -gt 100) { throw 'Invalid battery percent' }
    if ($Percent -ge 80) { return 'Inhibit' }
    if ($Percent -lt 50) { return 'Auto' }
    return $Previous
}
function Read-PolicyState([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { return [pscustomobject]@{Policy=$null;Corrupt=$false;Backup=$null;Error=$null} }
    try {
        $saved = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if (([string]$saved.Policy) -notin @('Auto','Inhibit')) { throw 'Invalid saved policy' }
        return [pscustomobject]@{Policy=[string]$saved.Policy;Corrupt=$false;Backup=$null;Error=$null}
    } catch {
        $err = $_.Exception.Message
        # A damaged state file is only a lost cache; firmware mode is the source of truth.
        $backup = $null
        try {
            $backup = $Path + '.corrupt-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
            Move-Item -LiteralPath $Path -Destination $backup -Force -ErrorAction Stop
        } catch { $backup = $null }
        return [pscustomobject]@{Policy=$null;Corrupt=$true;Backup=$backup;Error=$err}
    }
}
function Save-PolicyState([string]$Path,[string]$Policy) {
    $tmp = $Path + '.tmp'
    $json = [ordered]@{Policy=$Policy;Updated=(Get-Date).ToString('o')} | ConvertTo-Json
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    # WriteThrough + Flush(true): data reaches disk before the atomic rename.
    $fs = [IO.FileStream]::new($tmp,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    try {
        $fs.Write($bytes,0,$bytes.Length)
        $fs.Flush($true)
    } finally { $fs.Dispose() }
    if ([IO.File]::Exists($Path)) {
        [IO.File]::Replace($tmp,$Path,($Path+'.bak'))
    } else {
        [IO.File]::Move($tmp,$Path)
    }
}
if ($SelfTest) {
    $cases=@(@(80,'Auto','Inhibit'),@(79,'Auto','Auto'),@(50,'Inhibit','Inhibit'),@(49,'Inhibit','Auto'),@(50,'Auto','Auto'),@(79,'Inhibit','Inhibit'),@(100,'Auto','Inhibit'),@(0,'Inhibit','Auto'))
    foreach($c in $cases){ if ((Get-Policy $c[0] $c[1]) -ne $c[2]) { throw "Policy failed: $c" } }
    $p='Auto'; $sequence=@(79,80,79,50,49,50,80); $expected=@('Auto','Inhibit','Inhibit','Inhibit','Auto','Auto','Inhibit')
    for($i=0;$i -lt $sequence.Count;$i++){ $p=Get-Policy $sequence[$i] $p; if($p -ne $expected[$i]){throw 'Hysteresis sequence failed'} }
    $tmpDir=Join-Path ([IO.Path]::GetTempPath()) ('HPChargeStateTest-'+[guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmpDir | Out-Null
    try {
        $f=Join-Path $tmpDir 'state.json'
        $r=Read-PolicyState $f
        if($r.Corrupt -or $null -ne $r.Policy){throw 'Missing state should be empty and non-corrupt'}
        Save-PolicyState $f 'Inhibit'
        $r=Read-PolicyState $f
        if($r.Policy -ne 'Inhibit'){throw 'State first write failed'}
        Save-PolicyState $f 'Auto'
        $r=Read-PolicyState $f
        if($r.Policy -ne 'Auto'){throw 'State atomic replace failed'}
        Save-PolicyState $f 'Inhibit'
        $r=Read-PolicyState $f
        if($r.Policy -ne 'Inhibit'){throw 'State repeated replace with existing backup failed'}
        [IO.File]::WriteAllBytes($f,(New-Object byte[] 86))
        $r=Read-PolicyState $f
        if(!$r.Corrupt -or $null -ne $r.Policy -or !$r.Backup -or !(Test-Path -LiteralPath $r.Backup)){throw 'Corrupt state recovery failed'}
        if(Test-Path -LiteralPath $f){throw 'Corrupt state was not moved aside'}
    } finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Output 'PASS: 8 boundary cases, 7-step hysteresis, and state write/replace/corruption recovery. No hardware queried or written.'
    return
}
if (!$EnableControl) { throw 'Control disabled by default. Install only after the swollen battery is replaced/handled and safe operation confirmed.' }
$dataDir=Join-Path $env:ProgramData 'HPChargeController'
if (!(Test-Path $dataDir)) { throw 'Use the administrator installer first.' }
function Log($Kind,$Data) {
    try {
        $log=Join-Path $dataDir ('controller-'+(Get-Date -Format 'yyyyMMdd')+'.jsonl')
        [ordered]@{Time=(Get-Date).ToString('o');Kind=$Kind;Data=$Data} | ConvertTo-Json -Depth 6 -Compress | Add-Content -LiteralPath $log -Encoding UTF8
    } catch {
        # Logging must never take the controller down.
    }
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
    $state=Read-PolicyState $stateFile
    if($state.Corrupt){ Log 'StateRecovered' @{Backup=$state.Backup;Error=$state.Error} }
    $desired=$state.Policy
    $lastStatePolicy=$state.Policy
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
        # Persist only on change; a failed state write must not stop charge control.
        if($desired -ne $lastStatePolicy){
            try {
                Save-PolicyState $stateFile $desired
                $lastStatePolicy=$desired
                Log 'StateSaved' @{Policy=$desired}
            } catch {
                Log 'StateWriteError' $_.Exception.Message
            }
        }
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
