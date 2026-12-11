<#
.SYNOPSIS
  Local helper: enqueue a command for the RDP bridge agent and wait for the result.

.DESCRIPTION
  Reads the command from -CommandFile (recommended; handles any encoding including
  Cyrillic) or from -Command. Encodes it as base64(UTF-8), drops it into the shared
  inbox, then polls the outbox until the agent writes the result back.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File send.ps1 -CommandFile .\last-cmd.txt
#>
param(
    [string]$Command,
    [string]$CommandFile,
    [string]$Id,
    [int]$TimeoutSec = 120,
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

# Encode command as base64 (UTF-8 bytes).
$bytes = [System.Text.Encoding]::UTF8.GetBytes($Command)
$b64   = [System.Convert]::ToBase64String($bytes)

$cmdFile = Join-Path $inbox ($Id + '.cmd')
# Write without BOM so the agent's base64 decode is clean.
[System.IO.File]::WriteAllText($cmdFile, $b64, [System.Text.Encoding]::ASCII)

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
