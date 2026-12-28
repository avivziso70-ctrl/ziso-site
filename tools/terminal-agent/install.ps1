# Puts the terminal agent on the main office PC. Run ONLY after Aviv said so (it adds a scheduled task).
#   install.ps1           self-test, folder, token, task "Ziso Terminal Agent" (starts at logon, and now)
#   install.ps1 -Remove   stops and removes the task; the folder stays
# It changes nothing of Tranzila, Priority or the terminal. It prints the SHA-256 of the agent's token (never the
# token): that hash is what goes into ingest_tokens under the name 'terminal-agent'.
param([switch]$Remove)
$ErrorActionPreference = 'Stop'
$TASK = 'Ziso Terminal Agent'
$DIR = 'C:\ZisoTerminal'
if ($env:COMPUTERNAME -ne 'DESKTOP-93RUU4G') { throw "This is $env:COMPUTERNAME, not the main office PC. Nothing was done." }

if ($Remove) {
  Stop-ScheduledTask -TaskName $TASK -ErrorAction SilentlyContinue
  Unregister-ScheduledTask -TaskName $TASK -Confirm:$false -ErrorAction SilentlyContinue
  'Task removed.'; exit 0
}

$src = Join-Path $PSScriptRoot 'agent.ps1'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $src -SelfTest
if ($LASTEXITCODE -ne 0) { throw 'Self-test failed. Nothing was installed.' }

if (-not (Test-Path $DIR)) { New-Item -ItemType Directory -Path $DIR | Out-Null }
Copy-Item $src (Join-Path $DIR 'agent.ps1') -Force

# How do Priority's own input lines end? Only the last two bytes of its newest file are looked at.
$eol = 'none'
$last = Get-ChildItem (Join-Path $env:TEMP 'p*.txt') -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^p\d+\.txt$' -and $_.Length -gt 30 -and $_.Length -lt 200 } | Sort-Object LastWriteTime | Select-Object -Last 1
if ($last) { $b = [IO.File]::ReadAllBytes($last.FullName); if ($b[-1] -eq 10) { $eol = 'crlf' } } else { $eol = 'unknown' }
"Priority input file ending: $eol"

$cfgPath = Join-Path $DIR 'agent.json'
if (Test-Path $cfgPath) { $token = (Get-Content $cfgPath -Raw | ConvertFrom-Json).token }
else {
  $bytes = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $token = -join ($bytes | ForEach-Object { $_.ToString('x2') })
}
$eolCfg = 'none'; if ($eol -eq 'crlf') { $eolCfg = 'crlf' }
[IO.File]::WriteAllText($cfgPath, (@{ token = $token; eol = $eolCfg } | ConvertTo-Json -Compress), [Text.Encoding]::ASCII)
& icacls.exe $cfgPath /inheritance:r /grant:r "${env:USERNAME}:F" | Out-Null
$sha = [Security.Cryptography.SHA256]::Create()
'Token SHA-256: ' + (-join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($token)) | ForEach-Object { $_.ToString('x2') }))

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + (Join-Path $DIR 'agent.ps1') + '"')
$trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $TASK -Action $action -Trigger $trigger -Settings $settings -Description 'Ziso: runs a charge on the counter terminal when the till asks for one' -Force | Out-Null
Start-ScheduledTask -TaskName $TASK
"Task '$TASK' is registered and started."
