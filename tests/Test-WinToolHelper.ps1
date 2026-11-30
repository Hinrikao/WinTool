# Copyright (c) 2026 Henrique
# SPDX-License-Identifier: MIT
#requires -Version 7.0
$ErrorActionPreference = "Stop"
$script:WinToolRoot = Split-Path -Parent $PSScriptRoot
foreach ($file in [IO.File]::ReadAllLines((Join-Path $script:WinToolRoot "build/files.txt"))) {
    if ($file.Trim() -and -not $file.StartsWith("#")) { . (Join-Path $script:WinToolRoot $file.Trim()) }
}
Initialize-WinToolLocale -Language en -Force | Out-Null
if (-not (Test-WinToolAdministrator)) { throw "This test requires an elevated Windows CI runner." }
Add-Type -AssemblyName PresentationFramework
$script:WinToolWindow = [Windows.Window]::new()
$script:WinToolWindow.Content = [Windows.Controls.Grid]::new()
$script:WinToolWindow.Show()
$script:WinToolEntryPath = Join-Path $script:WinToolRoot "wintool.ps1"
try {
    # Exercise the real launcher, ACL, peer identity check and message exchange.
    # The Windows runner already has consent, so this requires no human UAC input.
    $script:WinToolPretendNonAdmin = $true
    if (-not (Request-WinToolElevatedHelper)) {
        foreach ($log in @((Get-WinToolLogPath), (Join-Path $env:TEMP "WinTool/wintool.log"))) {
            if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 30 | Write-Host }
        }
        throw "The packaged administrator helper did not connect."
    }
    $reply = Send-WinToolHelperCommand -Operation ping -TimeoutSeconds 5
    if (-not $reply.Ok -or $reply.Result -ne "pong") { throw "The packaged helper did not answer ping." }
    $process = $script:WinToolHelperProcess
    Close-WinToolHelperClient
    if (-not $process.WaitForExit(5000) -or $process.ExitCode -ne 0) { throw "The helper did not exit cleanly on disconnect." }
    Stop-WinToolElevatedHelper

    # A helper that exits before binding must be detected well before the connection deadline.
    $exited = Start-Process -FilePath $env:ComSpec -ArgumentList "/d /c exit 1" -PassThru -Wait
    $time = [Diagnostics.Stopwatch]::StartNew()
    $failed = $false
    $pipe = New-WinToolHelperServerPipe -Name ([guid]::NewGuid().ToString())
    try { Connect-WinToolHelperClient -Pipe $pipe -Process $exited -TimeoutSeconds 10 }
    catch { $failed = $true }
    finally { $exited.Dispose(); $pipe.Dispose() }
    if (-not $failed -or $time.Elapsed.TotalSeconds -ge 3) { throw "A dead helper blocked the client." }

    # Close the window while a live connection attempt is still waiting.
    $script:WinToolWindow.add_Closed({ $script:WinToolShuttingDown = $true })
    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(150)
    $timer.add_Tick({
        param($closeTimer, $tickData)
        $null = $tickData
        $closeTimer.Stop()
        $script:WinToolWindow.Close()
    })
    $timer.Start()
    $time.Restart()
    $failed = $false
    $pipe = New-WinToolHelperServerPipe -Name ([guid]::NewGuid().ToString())
    try { Connect-WinToolHelperClient -Pipe $pipe -TimeoutSeconds 10 }
    catch { $failed = $true }
    finally { $timer.Stop(); $pipe.Dispose() }
    if (-not $failed -or -not $script:WinToolShuttingDown -or $time.Elapsed.TotalSeconds -ge 3) {
        throw "Closing the window did not interrupt the helper connection."
    }
    Write-Output "Packaged helper ping, disconnect, early exit and responsive window close passed."
}
finally {
    Stop-WinToolElevatedHelper
    if ($script:WinToolWindow.IsVisible) { $script:WinToolWindow.Close() }
}
