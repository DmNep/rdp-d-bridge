# Payload для 0-start-bridge-agent.bat: снять старого агента и поднять нового скрыто с логами.
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.CommandLine -like '*rdp-bridge\agent.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Seconds 1
Start-Process -FilePath 'powershell.exe' `
    -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','\\tsclient\D\rdp-bridge\agent.ps1' `
    -WindowStyle Hidden `
    -RedirectStandardOutput 'D:\rdp-bridge\queue\agent-run.out.log' `
    -RedirectStandardError 'D:\rdp-bridge\queue\agent-run.err.log'
Start-Sleep -Seconds 2
$p = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.CommandLine -like '*rdp-bridge\agent.ps1*' })
Write-Output ('agent running: ' + $p.Count + ' pid=' + (@($p) | Select-Object -First 1).ProcessId)
