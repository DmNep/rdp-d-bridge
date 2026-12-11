<#
.SYNOPSIS
  Local helper: enqueue a command for the RDP bridge agent and wait for the result.

.DESCRIPTION
  Reads the command from -CommandFile (recommended; handles any encoding including
  Cyrillic) or from -Command. Encodes it as base64(UTF-8), writes a partial file,
  then renames it into the inbox so the agent never sees a half-written command.

  Default -TimeoutSec is 300. The agent lets a child run 240s and may spend another
  40s publishing the result, so a shorter default used to give up while the command
  was still running.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File send.ps1 -CommandFile .\last-cmd.txt
#>
param(
    [string]$Command,
    [string]$CommandFile,
    [string]$Id,
    [int]$TimeoutSec = 300,
    [string]$BridgeRoot = 'D:\rdp-bridge\queue'
)

if (-not [string]::IsNullOrEmpty($CommandFile)) {
    if (-not (Test-Path -LiteralPath $CommandFile)) {
        Write-Output ('ERROR: CommandFile not found: ' + $CommandFile)
        exit 1
    }
    $Command = [System.IO.File]::ReadAllText($CommandFile, [System.Text.Encoding]::UTF8)
}

if ([string]::IsNullOrWhiteSpace($Command)) {
    Write-Output 'ERROR: no command provided (use -Command or -CommandFile)'
    exit 1
}

if ([string]::IsNullOrEmpty($Id)) {
    $Id = [System.Guid]::NewGuid().ToString('N').Substring(0, 10)
}

$inbox  = Join-Path $BridgeRoot 'inbox'
$outbox = Join-Path $BridgeRoot 'outbox'
if (-not (Test-Path -LiteralPath $inbox))  { New-Item -ItemType Directory -Force -Path $inbox  | Out-Null }
if (-not (Test-Path -LiteralPath $outbox)) { New-Item -ItemType Directory -Force -Path $outbox | Out-Null }

$resultFile = Join-Path $outbox ($Id + '.out')
if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue }

$bytes = [System.Text.Encoding]::UTF8.GetBytes($Command)
$b64   = [System.Convert]::ToBase64String($bytes)

$cmdFile = Join-Path $inbox ($Id + '.cmd')
$partial = Join-Path $inbox ($Id + '.cmd.partial')
try {
    [System.IO.File]::WriteAllText($partial, $b64, [System.Text.Encoding]::ASCII)
    if (Test-Path -LiteralPath $cmdFile) { Remove-Item -LiteralPath $cmdFile -Force }
    [System.IO.File]::Move($partial, $cmdFile)
} finally {
    if (Test-Path -LiteralPath $partial) {
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
    }
}

Write-Output ('Sent command id=' + $Id + ' ; waiting up to ' + $TimeoutSec + 's ...')

$deadline = (Get-Date).AddSeconds($TimeoutSec)
while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $resultFile) {
        Start-Sleep -Milliseconds 250
        $content = [System.IO.File]::ReadAllText($resultFile, [System.Text.Encoding]::UTF8)
        Write-Output ('=== RESULT id=' + $Id + ' ===')
        Write-Output $content
        exit 0
    }
    Start-Sleep -Milliseconds 400
}

Write-Output ('TIMEOUT: no result for id=' + $Id + ' after ' + $TimeoutSec + 's (is the agent running?)')
exit 1
