$ErrorActionPreference='Stop'
$name='HP Charge Control 80-50'
Disable-ScheduledTask -TaskName $name | Out-Null
Stop-ScheduledTask -TaskName $name
Write-Host 'Task disabled and stopped. Firmware charge mode is unchanged. Use the separate manual Restore script only when safe.'
