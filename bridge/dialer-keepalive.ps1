# Auto-restart loop for rdp_conn gate dial (side A of the model tunnel).
# The dialer can die under load (ClipboardError: OpenClipboard ... under
# stream bursts - night of 11->12.12.2026); a proper fix lives in rdp_conn
# (retry/backoff), but until then the channel must not stay down because of
# one crash: restart with a small backoff and keep post-mortem logs.
$repo   = 'C:\Users\d.proskurnin\rdp_conn-x\rdp_conn-main'
$q      = 'D:\rdp-bridge\queue'
$log    = Join-Path $q 'dialer-keepalive.log'
$out    = Join-Path $q 'dialer.out.log'
$err    = Join-Path $q 'dialer.err.log'
$prevOut = Join-Path $q 'dialer.prev.out.log'
$prevErr = Join-Path $q 'dialer.prev.err.log'

while ($true) {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    # preserve the crash trace of the previous run
    if (Test-Path -LiteralPath $out) { Copy-Item -LiteralPath $out -Destination $prevOut -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $err) { Copy-Item -LiteralPath $err -Destination $prevErr -Force -ErrorAction SilentlyContinue }

    $env:RDPCONN_DENSE = '1'
    $p = Start-Process -FilePath 'python' `
        -ArgumentList '-m','rdpconn','gate','dial','--peer-id','A','--hotkey','ctrl+alt+f9' `
        -WorkingDirectory $repo -WindowStyle Hidden `
        -RedirectStandardOutput $out -RedirectStandardError $err -PassThru
    Add-Content -LiteralPath $log -Value ("[$ts] dialer started pid=" + $p.Id)
    Wait-Process -Id $p.Id -ErrorAction SilentlyContinue
    $ts2 = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Add-Content -LiteralPath $log -Value ("[$ts2] dialer exited code=" + $p.ExitCode + ", restart in 3s")
    Start-Sleep -Seconds 3
}
