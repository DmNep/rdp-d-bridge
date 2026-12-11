<#
.SYNOPSIS
  RDP Bridge Agent - runs on the remote server, polls a shared inbox over the
  redirected drive (\\tsclient\D\rdp-bridge\queue) and executes commands.

.DESCRIPTION
  No admin rights required. Runs as the current user.
  Stop with Ctrl+C in this window, or by creating a STOP file in the bridge root.

  Protocol:
    inbox\<id>.cmd   -> base64(UTF-8) of a PowerShell script. The sender writes
                        a partial name and renames into place, so a .cmd is complete.
    done\<id>.cmd    -> claim. The script runs only after this rename succeeds.
    outbox\<id>.out  -> "EXIT:<code>\n" + captured stdout/stderr
  Invalid base64 is reported and not executed.
  A child that exceeds the timeout takes its process tree with it (taskkill /T).
  Result and log writes run in their own process and are killed on timeout,
  so a stalled \\tsclient call cannot freeze the loop or linger.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File agent.ps1
#>
param(
    [string]$BridgeRoot = '\\tsclient\D\rdp-bridge\queue',
    [int]$PollMs = 700
)

$ErrorActionPreference = 'Continue'

# Single instance: two agents over one queue cause lost results and double execution.
$agentMutex = New-Object System.Threading.Mutex($false, 'RdpBridgeAgentMutex')
if (-not $agentMutex.WaitOne(0)) {
    Write-Host 'another RDP Bridge Agent is already running in this session - exiting.'
    exit 1
}

# Force UTF-8 for the whole chain so non-ASCII (Cyrillic, symbols) survives the
# round-trip through the child powershell.exe stdout instead of the OEM codepage.
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$inbox    = Join-Path $BridgeRoot 'inbox'
$doneDir  = Join-Path $inbox 'done'
$outbox   = Join-Path $BridgeRoot 'outbox'
$getDir   = Join-Path $outbox 'get'
$putDir   = Join-Path $BridgeRoot 'put'
$logFile  = Join-Path $BridgeRoot 'agent.log'
$stopFlag = Join-Path $BridgeRoot 'STOP'
$powershellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$taskkillExe = Join-Path $env:SystemRoot 'System32\taskkill.exe'

function Stop-ProcessTree([System.Diagnostics.Process]$Process) {
    if ($null -eq $Process) { return }
    try { if ($Process.HasExited) { return } } catch { return }
    try {
        Start-Process -FilePath $taskkillExe -ArgumentList ('/F /T /PID ' + $Process.Id) `
            -WindowStyle Hidden -Wait | Out-Null
    } catch { }
    try {
        $exited = $Process.WaitForExit(5000)
        if (-not $exited) { $Process.Kill() }
    } catch { }
}

function Invoke-ProcessWithTimeout([string]$FilePath, [string]$Arguments, [int]$TimeoutMs) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $exited = $proc.WaitForExit($TimeoutMs)
    if (-not $exited) {
        Stop-ProcessTree $proc
        return 124
    }
    return $proc.ExitCode
}

function Invoke-Helper([string]$Body, [string]$Source, [string]$Destination, [int]$TimeoutSec) {
    $helper = Join-Path $env:TEMP ('rdpbridge_copy_' + [guid]::NewGuid().ToString('N') + '.ps1')
    try {
        Set-Content -LiteralPath $helper -Value $Body -Encoding ASCII
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $helper + '" -Source "' + $Source + '" -Destination "' + $Destination + '"'
        $code = Invoke-ProcessWithTimeout -FilePath $powershellExe -Arguments $arg -TimeoutMs ($TimeoutSec * 1000)
        return ($code -eq 0)
    } catch {
        return $false
    } finally {
        Remove-Item -LiteralPath $helper -Force -ErrorAction SilentlyContinue
    }
}

function Write-RemoteText([string]$Destination, [string]$Content, [int]$TimeoutSec) {
    # Local temp first: the bytes that can stall live in a process we can kill.
    $local = Join-Path $env:TEMP ('rdpbridge_payload_' + [guid]::NewGuid().ToString('N'))
    $body = @'
param([string]$Source, [string]$Destination)
$ErrorActionPreference = 'Stop'
$tmp = $Destination + '.tmp'
Copy-Item -LiteralPath $Source -Destination $tmp -Force
Move-Item -LiteralPath $tmp -Destination $Destination -Force
'@
    try {
        $utf8bom = New-Object System.Text.UTF8Encoding $true
        [System.IO.File]::WriteAllText($local, $Content, $utf8bom)
        return Invoke-Helper -Body $body -Source $local -Destination $Destination -TimeoutSec $TimeoutSec
    } catch {
        return $false
    } finally {
        Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue
    }
}

function Add-RemoteLine([string]$Destination, [string]$Line, [int]$TimeoutSec) {
    $local = Join-Path $env:TEMP ('rdpbridge_log_' + [guid]::NewGuid().ToString('N'))
    $body = @'
param([string]$Source, [string]$Destination)
$ErrorActionPreference = 'Stop'
$line = [System.IO.File]::ReadAllText($Source)
Add-Content -LiteralPath $Destination -Value $line -Encoding UTF8
'@
    try {
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($local, $Line, $utf8)
        return Invoke-Helper -Body $body -Source $local -Destination $Destination -TimeoutSec $TimeoutSec
    } catch {
        return $false
    } finally {
        Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue
    }
}

function Write-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    $ok = Add-RemoteLine -Destination $logFile -Line $line -TimeoutSec 5
    if (-not $ok) {
        Write-Host ('log write timed out: ' + $msg)
    }
}

foreach ($d in @($inbox, $doneDir, $outbox, $getDir, $putDir)) {
    if (-not (Test-Path -LiteralPath $d)) {
        New-Item -ItemType Directory -Force -Path $d | Out-Null
    }
}

Write-Host '=== RDP Bridge Agent ==='
Write-Host ('BridgeRoot    : ' + $BridgeRoot)
Write-Host ('Poll interval : ' + $PollMs + ' ms')
Write-Host 'Stop: Ctrl+C here, or create a STOP file in the bridge root.'
Write-Host ''
Write-Log ('agent started, bridge=' + $BridgeRoot)

while ($true) {
    if (Test-Path -LiteralPath $stopFlag) {
        Write-Host 'STOP flag detected - exiting.'
        Write-Log 'agent stopping (STOP flag)'
        break
    }

    try {
        # Extension check, not -Filter *.cmd: the Win32 filter also matches
        # names like id.cmd.partial through 8.3 short names.
        $pending = @(Get-ChildItem -LiteralPath $inbox -File -ErrorAction Stop |
                     Where-Object { $_.Extension -eq '.cmd' } |
                     Sort-Object -Property Name)

        foreach ($item in $pending) {
            $id = $item.BaseName
            $doneFile = Join-Path $doneDir $item.Name

            # Claim first. A failed move leaves the file in inbox for a later poll
            # and must not run the script (that was the double-execution hole).
            try {
                Move-Item -LiteralPath $item.FullName -Destination $doneFile -Force -ErrorAction Stop
            } catch {
                Write-Log ($id + ': claim failed, left in inbox: ' + $_.Exception.Message)
                continue
            }

            $payload = ''
            $readError = $null
            try {
                $payload = [System.IO.File]::ReadAllText($doneFile).Trim()
            } catch {
                $readError = $_.Exception.Message
            }

            $scriptText = ''
            $decodeError = $null
            if ($readError) {
                $decodeError = $readError
            } elseif ($payload.Length -gt 0) {
                try {
                    $scriptText = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($payload))
                } catch {
                    $decodeError = $_.Exception.Message
                }
            }

            $resultFile = Join-Path $outbox ($id + '.out')
            $exitCode = 0
            $output = ''

            if ($decodeError) {
                $output = 'AGENT-ERROR: invalid base64: ' + $decodeError
                $exitCode = 1
            } elseif ($scriptText.Trim().Length -eq 0) {
                $output = '(empty command)'
            } else {
                $tmpScript = Join-Path $env:TEMP ('rdpbridge_' + $id + '.ps1')
                try {
                    $prelude = '[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; $OutputEncoding=[System.Text.Encoding]::UTF8;' + [Environment]::NewLine
                    Set-Content -LiteralPath $tmpScript -Value ($prelude + $scriptText) -Encoding UTF8

                    $psi = New-Object System.Diagnostics.ProcessStartInfo
                    $psi.FileName = $powershellExe
                    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $tmpScript + '"'
                    $psi.UseShellExecute = $false
                    $psi.RedirectStandardOutput = $true
                    $psi.RedirectStandardError = $true
                    $psi.CreateNoWindow = $true
                    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
                    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
                    $proc = [System.Diagnostics.Process]::Start($psi)
                    $outTask = $proc.StandardOutput.ReadToEndAsync()
                    $errTask = $proc.StandardError.ReadToEndAsync()
                    $childTimeoutMs = 240000
                    if ($env:RDPBRIDGE_CHILD_TIMEOUT_MS) { $childTimeoutMs = [int]$env:RDPBRIDGE_CHILD_TIMEOUT_MS }
                    $exited = $proc.WaitForExit($childTimeoutMs)
                    if (-not $exited) {
                        Stop-ProcessTree $proc
                        try { $null = $outTask.Wait(2000) } catch { }
                        try { $null = $errTask.Wait(2000) } catch { }
                        $output = '(child killed by agent: exceeded ' + [math]::Round($childTimeoutMs / 1000) + 's)'
                        $stderrTxt = ''
                        $exitCode = 124
                    } else {
                        $null = $outTask.Wait()
                        $null = $errTask.Wait()
                        $output = $outTask.Result
                        $stderrTxt = $errTask.Result
                        $exitCode = $proc.ExitCode
                    }
                    if (-not [string]::IsNullOrEmpty($stderrTxt)) {
                        $output = $output + '--- stderr ---' + [Environment]::NewLine + $stderrTxt
                    }
                } catch {
                    $output = 'AGENT-ERROR: ' + $_.Exception.Message
                    $exitCode = 1
                } finally {
                    if (Test-Path -LiteralPath $tmpScript) {
                        Remove-Item -LiteralPath $tmpScript -Force -ErrorAction SilentlyContinue
                    }
                }
            }

            $body = 'EXIT:' + $exitCode + [Environment]::NewLine + $output
            $published = Write-RemoteText -Destination $resultFile -Content $body -TimeoutSec 20
            if (-not $published) {
                Write-Log ($id + ': result write timed out, retry')
                $published = Write-RemoteText -Destination $resultFile -Content $body -TimeoutSec 20
            }
            if (-not $published) {
                Write-Log ($id + ': result lost, redirector did not accept the write')
            }

            $ts = Get-Date -Format 'HH:mm:ss'
            Write-Host ('[' + $ts + '] ran ' + $id + '  exit=' + $exitCode)
            Write-Log ($id + ': exit=' + $exitCode)
        }
    } catch {
        $ts = Get-Date -Format 'HH:mm:ss'
        Write-Host ('[' + $ts + '] loop error: ' + $_.Exception.Message)
        Write-Log ('loop error: ' + $_.Exception.Message)
    }

    Start-Sleep -Milliseconds $PollMs
}

Write-Host 'Agent stopped.'
