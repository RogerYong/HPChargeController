param([switch]$ConfirmBatterySafe)
$ErrorActionPreference='Stop'
if(!$ConfirmBatterySafe){throw 'Not installed. First replace/handle the swollen battery and confirm safe operation, then use -ConfirmBatterySafe.'}
$principal=New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if(!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Run in Administrator PowerShell'}
$name='HP Charge Control 80-50'
if(Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue){throw 'Task already exists; inspect it before replacing.'}
$codeDir=Join-Path $env:ProgramFiles 'HPChargeController'
$dataDir=Join-Path $env:ProgramData 'HPChargeController'
foreach($path in @($codeDir,$dataDir)){
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    # SYSTEM and administrators write; ordinary users read only.
    $acl=New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true,$false)
    foreach($entry in @(@('S-1-5-18','FullControl'),@('S-1-5-32-544','FullControl'),@('S-1-5-32-545','ReadAndExecute'))){
        $sid=New-Object Security.Principal.SecurityIdentifier($entry[0])
        $rule=New-Object Security.AccessControl.FileSystemAccessRule($sid,$entry[1],'ContainerInherit,ObjectInherit','None','Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $path -AclObject $acl
}
$dest=Join-Path $codeDir 'controller.ps1'
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'controller.ps1') -Destination $dest -Force
$exe=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$action=New-ScheduledTaskAction -Execute $exe -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$dest+'" -EnableControl')
$trigger=New-ScheduledTaskTrigger -AtStartup
$trigger.Delay='PT30S'
$settings=New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
$identity=New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Settings $settings -Principal $identity -Description 'HP 83A9/F.32: inhibit >=80%, restore <50%, preserve hysteresis; poll 30 seconds.' | Out-Null
Start-ScheduledTask -TaskName $name
Write-Host "Installed and started: $name"
Write-Host "Inspect logs at $dataDir. Startup/SYSTEM execution still requires verification."
