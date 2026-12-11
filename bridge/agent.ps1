<#
.SYNOPSIS
  RDP Bridge Agent - runs on the remote server, polls a shared inbox over the
  redirected drive (\\tsclient\C\...) and executes commands sent by the local side.

.DESCRIPTION
  No admin rights required. Runs as the current user.
  Stop with Ctrl+C in this window, or by creating a STOP file in the bridge root.

  Protocol:
    inbox\<id>.cmd   -> base64(UTF-8) of a PowerShell script to run
    outbox\<id>.out  -> "EXIT:<code>\n" + captured stdout/stderr
  Results are written atomically (.tmp then move).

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

function Write-Log([string]$msg) {
    # Log writes go through a job with a hard timeout: Add-Content over \\tsclient
    # can stall like any other file op on the redirector, and a stalled log must
    # never freeze the agent loop (night of 11->12.12 lesson, part 3).
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    $job = $null
    try {
        $job = Start-Job -ScriptBlock {
            param($p, $l)
            Add-Content -LiteralPath $p -Value $l -Encoding UTF8
        } -ArgumentList $logFile, $line
        if (-not (Wait-Job -Job $job -Timeout 5)) {
            try { Stop-Job -Job $job -ErrorAction SilentlyContinue } catch { }
        }
    } catch { } finally {
        if ($job) { try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { } }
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
        $pending = @(Get-ChildItem -LiteralPath $inbox -Filter '*.cmd' -File -ErrorAction Stop |
                     Sort-Object -Property Name)

        foreach ($item in $pending) {
            $id      = $item.BaseName
            $cmdFile = $item.FullName

            # Read payload first (base64), then move the file to done.
            $payload = ''
            try { $payload = [System.IO.File]::ReadAllText($cmdFile) } catch { $payload = '' }
            $payload = $payload.Trim()

            try {
                Move-Item -LiteralPath $cmdFile -Destination (Join-Path $doneDir $item.Name) -Force -ErrorAction Stop
            } catch { }

            # Decode base64 -> UTF-8 script text (fallback: treat payload as raw text).
            $scriptText = ''
            if ($payload.Length -gt 0) {
                try {
                    $scriptText = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($payload))
                } catch {
                    $scriptText = $payload
                }
            }

            $resultFile = Join-Path $outbox ($id + '.out')
            $tmpScript  = Join-Path $env:TEMP ('rdpbridge_' + $id + '.ps1')

            $exitCode = 0
            $output   = ''

            if ($scriptText.Trim().Length -gt 0) {
                try {
                    # Prelude makes the child emit UTF-8; the parent decodes UTF-8 above.
                    $prelude = '[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; $OutputEncoding=[System.Text.Encoding]::UTF8;' + [Environment]::NewLine
                    # UTF8 (with BOM on PS5.1) so non-ASCII in the command survives.
                    Set-Content -LiteralPath $tmpScript -Value ($prelude + $scriptText) -Encoding UTF8

                    # Capture stdout/stderr cleanly via .Process (no NativeCommandError
                    # wrapping), decoding both streams as UTF-8 to match the child output.
                    $psi = New-Object System.Diagnostics.ProcessStartInfo
                    $psi.FileName = 'powershell.exe'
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
                    # Hardening: the child process must not hold the agent hostage forever
                    # (night of 11->12.12: tune1/redeploy1/dense1 hung on this Wait()).
                    $childTimeoutMs = 240000
                    if ($env:RDPBRIDGE_CHILD_TIMEOUT_MS) { $childTimeoutMs = [int]$env:RDPBRIDGE_CHILD_TIMEOUT_MS }
                    $exited = $proc.WaitForExit($childTimeoutMs)
                    if (-not $exited) {
                        try { $proc.Kill() } catch { }
                        Start-Sleep -Milliseconds 300
                        try { $outTask.Wait(2000); $errTask.Wait(2000) } catch { }
                        $output    = '(child killed by agent: exceeded ' + [math]::Round($childTimeoutMs / 1000) + 's)'
                        $stderrTxt = ''
                        $exitCode  = 124
                    } else {
                        $outTask.Wait()
                        $errTask.Wait()
                        $output    = $outTask.Result
                        $stderrTxt = $errTask.Result
                        $exitCode  = $proc.ExitCode
                    }
                    if (-not [string]::IsNullOrEmpty($stderrTxt)) {
                        $output = $output + '--- stderr ---' + [Environment]::NewLine + $stderrTxt
                    }
                } catch {
                    $output   = 'AGENT-ERROR: ' + $_.Exception.Message
                    $exitCode = 1
                } finally {
                    if (Test-Path -LiteralPath $tmpScript) {
                        Remove-Item -LiteralPath $tmpScript -Force -ErrorAction SilentlyContinue
                    }
                }
            } else {
                $output = '(empty command)'
            }

            # Atomic write of the result. Guarded twice: try/catch for exceptions,
            # and a background job with a hard timeout for redirector stalls
            # (a frozen Set-Content/Move-Item over \\tsclient must not kill the agent).
            $writeJob = $null
            try {
                $writeJob = Start-Job -ScriptBlock {
                    param($tmp, $final, $header, $out)
                    Set-Content -LiteralPath $tmp -Value ($header + [Environment]::NewLine + $out) -Encoding UTF8
                    Move-Item -LiteralPath $tmp -Destination $final -Force
                } -ArgumentList ($resultFile + '.tmp'), $resultFile, ('EXIT:' + $exitCode), $output
                if (-not (Wait-Job -Job $writeJob -Timeout 20)) {
                    Write-Log ($id + ': result write timed out (redirector stall), job killed')
                    try { Stop-Job -Job $writeJob -ErrorAction SilentlyContinue } catch { }
                }
            } catch {
                Write-Log ($id + ': result write failed: ' + $_.Exception.Message)
            } finally {
                if ($writeJob) { try { Remove-Job -Job $writeJob -Force -ErrorAction SilentlyContinue } catch { } }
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
