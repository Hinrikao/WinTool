# Copyright (c) 2026 Henrique
# SPDX-License-Identifier: MIT
#requires -Version 5.1

<#
.SYNOPSIS
    Open the real WinTool window on PowerShell 7, time startup, and fail on a crash.
.DESCRIPTION
    Runs ShowDialog for 20 seconds with a dispatcher heartbeat, prints a phase
    table and any dispatcher gaps, captures the first painted frame, and fails
    if that frame is a white window or if an exception escapes the dispatcher.
    Fails if the first frame is over 2000 ms, if a dispatcher gap exceeds
    200 ms in the first 20 seconds, or if Home analysis does not finish.
#>
$ErrorActionPreference = "Stop"

if ($env:OS -ne "Windows_NT") {
    Write-Output "Skipping the startup test: this test runs on Windows."
    exit 0
}

if ($PSVersionTable.PSVersion.Major -lt 7) {
    throw "The startup test must run on PowerShell 7 (pwsh -STA)."
}

$apartment = [System.Threading.Thread]::CurrentThread.GetApartmentState()
if ($apartment -ne "STA") {
    throw "Run the startup test with pwsh -STA. The current apartment is $apartment."
}

$script:WinToolRoot = Split-Path -Parent $PSScriptRoot
$script:WinToolEmbedded = $null
$script:WinToolApplyProfile = $null
$script:WinToolUnattended = $false
$script:WinToolShowConsole = $false
$script:WinToolEntryPath = $null
$script:WinToolVersion = ([System.IO.File]::ReadAllText((Join-Path $script:WinToolRoot "build/version.txt"))).Trim()
$env:WINTOOL_HIDDEN = "1"
$log = Join-Path ([System.IO.Path]::GetTempPath()) ("wintool-startup-" + [guid]::NewGuid().ToString("N") + ".log")
$env:WINTOOL_STARTUP_LOG = $log
$script:StartupShot = Join-Path ([System.IO.Path]::GetTempPath()) ("wintool-first-frame-" + [guid]::NewGuid().ToString("N") + ".png")
if (-not [string]::IsNullOrWhiteSpace($env:WINTOOL_SHOT_DIR)) {
    if (-not (Test-Path -LiteralPath $env:WINTOOL_SHOT_DIR)) {
        New-Item -ItemType Directory -Path $env:WINTOOL_SHOT_DIR -Force | Out-Null
    }
    $script:StartupShot = Join-Path $env:WINTOOL_SHOT_DIR "startup-first-frame.png"
    if (-not [string]::IsNullOrWhiteSpace($env:WINTOOL_TEST_CULTURE)) {
        $script:StartupShot = Join-Path $env:WINTOOL_SHOT_DIR ("startup-first-frame-" + $env:WINTOOL_TEST_CULTURE + ".png")
    }
}

$sourceMarks = [ordered]@{}
$sourceStamp = [System.Diagnostics.Stopwatch]::StartNew()
foreach ($relative in [System.IO.File]::ReadAllLines((Join-Path $script:WinToolRoot "build/files.txt"))) {
    $trimmed = $relative.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith("#")) { continue }
    $fileStamp = [System.Diagnostics.Stopwatch]::StartNew()
    . (Join-Path $script:WinToolRoot ($trimmed -replace '\\', '/'))
    $sourceMarks[$trimmed] = [int]$fileStamp.ElapsedMilliseconds
}
$sourceMs = [int]$sourceStamp.ElapsedMilliseconds

# WINTOOL_TEST_CULTURE runs the window as a Windows with that display
# language (pt-BR in CI), through the same automatic detection users get.
$script:StartupCulture = [string]$env:WINTOOL_TEST_CULTURE
$script:StartupTag = "en"
if (-not [string]::IsNullOrWhiteSpace($script:StartupCulture)) {
    $culture = [System.Globalization.CultureInfo]::GetCultureInfo($script:StartupCulture)
    [System.Globalization.CultureInfo]::CurrentUICulture = $culture
    [System.Globalization.CultureInfo]::DefaultThreadCurrentUICulture = $culture
    $script:WinToolPreferencesPath = Join-Path ([System.IO.Path]::GetTempPath()) ("wintool-startup-prefs-" + [guid]::NewGuid().ToString("N") + ".json")
    $script:StartupTag = Initialize-WinToolLocale -Language auto -Force
    Write-Output ("Display language {0} resolved to {1}." -f $script:StartupCulture, $script:StartupTag)
    if ($script:StartupCulture -like "pt*" -and $script:StartupTag -ne "pt-BR") {
        throw ("A {0} display language should give pt-BR, got {1}." -f $script:StartupCulture, $script:StartupTag)
    }
}
else {
    Initialize-WinToolLocale -Language en -Force | Out-Null
}
$script:WinToolStartupStamp = [System.Diagnostics.Stopwatch]::StartNew()
$script:StartupErrors = New-Object System.Collections.Generic.List[string]
$script:StartupWhiteShare = -1
$script:StartupShown = $false

function Get-WinToolStartupFrame {
    param($Window)
    if ($null -eq $Window) { return }
    $width = [Math]::Max(1, [int]$Window.ActualWidth)
    $height = [Math]::Max(1, [int]$Window.ActualHeight)
    $bitmap = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($width, $height, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $backdrop = New-Object System.Windows.Media.DrawingVisual
    $context = $backdrop.RenderOpen()
    $brush = $Window.Background
    if ($null -eq $brush) { $brush = [System.Windows.Media.Brushes]::Black }
    $context.DrawRectangle($brush, $null, [System.Windows.Rect]::new(0, 0, $width, $height))
    $context.Close()
    $bitmap.Render($backdrop)
    $bitmap.Render($Window)
    $bitmap.Freeze()
    return $bitmap
}

function Save-WinToolStartupFrame {
    param($Bitmap)
    $width = $Bitmap.PixelWidth
    $height = $Bitmap.PixelHeight
    $pixels = New-Object byte[] ($width * $height * 4)
    $bitmap.CopyPixels($pixels, $width * 4, 0)
    $white = 0
    $sampled = 0
    for ($i = 0; $i -lt $pixels.Length; $i += 16) {
        $b = [int]$pixels[$i]
        $g = [int]$pixels[$i + 1]
        $r = [int]$pixels[$i + 2]
        $a = [int]$pixels[$i + 3]
        if ($a -lt 16) { continue }
        $sampled++
        if ($r -ge 240 -and $g -ge 240 -and $b -ge 240) { $white++ }
    }
    if ($sampled -gt 0) {
        $script:StartupWhiteShare = [math]::Round((100.0 * $white) / $sampled, 1)
    }
    try {
        $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
        $stream = [System.IO.File]::Create($script:StartupShot)
        try { $encoder.Save($stream) } finally { $stream.Dispose() }
    }
    catch {
        $null = $_.Exception.Message
    }
}

$parseMs = $null
$built = Join-Path $script:WinToolRoot "wintool.ps1"
if (Test-Path -LiteralPath $built) {
    $parseStamp = [System.Diagnostics.Stopwatch]::StartNew()
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($built, [ref]$tokens, [ref]$parseErrors)
    $parseMs = [int]$parseStamp.ElapsedMilliseconds
    if (@($parseErrors).Count -gt 0) {
        throw ("wintool.ps1 does not parse: " + $parseErrors[0].ToString())
    }
    Write-Output ("wintool.ps1 parse: {0} ms ({1:N1} MB)" -f $parseMs, ((Get-Item -LiteralPath $built).Length / 1MB))
}

function Save-WinToolStartupShot {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($env:WINTOOL_SHOT_DIR) -or $null -eq $script:WinToolWindow) { return }
    try {
        $script:WinToolWindow.UpdateLayout()
        $bitmap = Get-WinToolStartupFrame -Window $script:WinToolWindow
        $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
        $path = Join-Path $env:WINTOOL_SHOT_DIR ("window-" + $script:StartupTag + "-" + $Name + ".png")
        $stream = [System.IO.File]::Create($path)
        try { $encoder.Save($stream) } finally { $stream.Dispose() }
        Write-Host ("Screenshot: " + $path)
    }
    catch { [void]$script:StartupErrors.Add("Screenshot " + $Name + ": " + $_.Exception.Message) }
}

function Get-WinToolStartupEnglishText {
    # Visible text that is an English UI string whose pt-BR differs.
    param($Root)
    $map = @{}
    foreach ($key in @($script:WinToolEnglishText.Keys)) {
        $en = [string]$script:WinToolEnglishText[$key]
        $pt = [string]$script:WinToolText[$key]
        if ($en -match '[A-Za-z]{3}' -and -not [string]::IsNullOrEmpty($pt) -and $pt -ne $en) { $map[$en.Trim()] = $key }
    }
    $found = New-Object System.Collections.Generic.List[string]
    $visit = New-Object System.Collections.Generic.Queue[object]
    $visit.Enqueue($Root)
    while ($visit.Count -gt 0) {
        $node = $visit.Dequeue()
        if ($null -eq $node) { continue }
        if ($node -is [System.Windows.UIElement] -and [string]$node.Visibility -ne "Visible") { continue }
        foreach ($prop in @("Text", "Content", "Header", "ToolTip")) {
            try {
                $value = $node.$prop
                if ($value -is [string] -and $map.ContainsKey($value.Trim())) { [void]$found.Add($value.Trim()) }
            }
            catch { $null = $_.Exception.Message }
        }
        try {
            foreach ($child in [System.Windows.LogicalTreeHelper]::GetChildren($node)) {
                if ($child -is [System.Windows.DependencyObject]) { $visit.Enqueue($child) }
            }
        }
        catch { $null = $_.Exception.Message }
    }
    return @($found | Select-Object -Unique)
}

$script:StartupEnglish = New-Object System.Collections.Generic.List[string]
$script:TerminalOpenMs = -1
$script:StartupHarness = New-Object System.Collections.Generic.List[object]
$script:TerminalOpenAt = -1

try {
    $window = New-WinToolWindow -DeferViews
    $script:WinToolSessionExit = $false
    Register-WinToolUiEvent -Control $window -EventName "ContentRendered" -Name "Startup first frame" -Action {
        $window = $script:WinToolWindow
        try {
            Show-WinToolWindowAfterRender -Window $window
            $window.UpdateLayout()
            Write-WinToolStartupMark -Name "firstFrameMs"
            $script:StartupBitmap = Get-WinToolStartupFrame -Window $window
            $script:StartupShown = $true
        }
        catch {
            [void]$script:StartupErrors.Add($_.Exception.Message)
        }
    }
    # At 11 s: check and shoot Home. At 12 s: open Terminal for the first time
    # and time it; the dispatcher heartbeat records any freeze it causes.
    $script:StartupSteps = New-Object System.Windows.Threading.DispatcherTimer
    $script:StartupSteps.Interval = [TimeSpan]::FromSeconds(11)
    $script:StartupStep = 0
    $script:StartupSteps.add_Tick({
            $script:StartupStep++
            $harnessStart = [int]$script:WinToolStartupStamp.ElapsedMilliseconds
            try {
                if ($script:StartupStep -eq 1) {
                    if ($script:StartupTag -eq "pt-BR") {
                        foreach ($text in @(Get-WinToolStartupEnglishText -Root $script:WinToolWindow)) { [void]$script:StartupEnglish.Add("Home: " + $text) }
                    }
                    Save-WinToolStartupShot -Name "home"
                    $script:StartupSteps.Interval = [TimeSpan]::FromSeconds(1)
                }
                elseif ($script:StartupStep -eq 2) {
                    $script:TerminalOpenAt = [int]$script:WinToolStartupStamp.ElapsedMilliseconds
                    $clock = [System.Diagnostics.Stopwatch]::StartNew()
                    Switch-WinToolView -Name "Terminal"
                    $script:WinToolWindow.UpdateLayout()
                    $script:TerminalOpenMs = [int]$clock.ElapsedMilliseconds
                    $script:StartupSteps.Interval = [TimeSpan]::FromSeconds(3)
                }
                elseif ($script:StartupStep -eq 3) {
                    if ($script:StartupTag -eq "pt-BR") {
                        foreach ($text in @(Get-WinToolStartupEnglishText -Root $script:WinToolWindow)) { [void]$script:StartupEnglish.Add("Terminal: " + $text) }
                    }
                    Save-WinToolStartupShot -Name "terminal"
                    # Every other page, as a user would open it.
                    foreach ($view in @("Install", "Tweaks", "Drivers", "Updates", "Fixes", "Features", "Config")) {
                        Switch-WinToolView -Name $view
                        $script:WinToolWindow.UpdateLayout()
                        if ($script:StartupTag -eq "pt-BR") {
                            foreach ($text in @(Get-WinToolStartupEnglishText -Root (Get-WinToolUi -Name ("View" + $view)))) { [void]$script:StartupEnglish.Add($view + ": " + $text) }
                        }
                        Save-WinToolStartupShot -Name $view.ToLowerInvariant()
                    }
                    Switch-WinToolView -Name "Home"
                    $script:StartupSteps.Stop()
                }
            }
            catch { [void]$script:StartupErrors.Add("Startup step " + $script:StartupStep + ": " + $_.Exception.Message) }
            if ($script:StartupStep -ne 2) {
                # Screenshots and the text scan are test work, not WinTool work.
                [void]$script:StartupHarness.Add(@($harnessStart, [int]$script:WinToolStartupStamp.ElapsedMilliseconds))
            }
        })
    $script:StartupSteps.Start()
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(24)
    $timer.add_Tick({
            $timer.Stop()
            if ($null -ne $script:WinToolWindow) { $script:WinToolWindow.Close() }
        }.GetNewClosure())
    $timer.Start()
    $null = $window.ShowDialog()
}
catch {
    [void]$script:StartupErrors.Add($_.Exception.Message)
    throw
}
finally {
    try { Stop-WinToolBackgroundWork } catch { $null = $_.Exception.Message }
}

if ($null -ne $script:StartupBitmap) { Save-WinToolStartupFrame -Bitmap $script:StartupBitmap }

$uiErrors = @()
try { $uiErrors = @(@(Get-WinToolUiError) | Where-Object { $null -ne $_ }) } catch { $null = $_.Exception.Message }
foreach ($uiError in $uiErrors) {
    $name = [string]$uiError.Name
    $message = [string]$uiError.Message
    if ([string]::IsNullOrWhiteSpace($name) -and [string]::IsNullOrWhiteSpace($message)) { continue }
    [void]$script:StartupErrors.Add(($name + ": " + $message))
}

if ($null -ne $sourceMs) {
    Write-Output ("source tree: {0} ms" -f $sourceMs)
    foreach ($key in @($sourceMarks.Keys)) {
        if ([int]$sourceMarks[$key] -ge 5) {
            Write-Output ("source {0}: {1} ms" -f $key, $sourceMarks[$key])
        }
    }
}
if ($null -ne $script:WinToolStartupMarks) {
    if ($null -ne $parseMs) { $script:WinToolStartupMarks["scriptParseMs"] = $parseMs }
    if ($null -ne $sourceMs) { $script:WinToolStartupMarks["sourceTreeMs"] = $sourceMs }
    Write-WinToolStartupLog
}
Write-WinToolStartupPhaseTable
if ($null -ne $script:WinToolState -and $null -ne $script:WinToolState.Home) {
    $hs = $script:WinToolState.Home
    $done = @($hs.Results.Keys) -join ","
    Write-Output ("Home analysis phase={0} results={1} pending={2}" -f [string]$hs.Phase, $done, $hs.Pending.Count)
}

Write-Output ("Terminal first open: {0} ms on the UI thread (at {1} ms)." -f $script:TerminalOpenMs, $script:TerminalOpenAt)
if ($script:StartupEnglish.Count -gt 0) {
    [void]$script:StartupErrors.Add("English text in the pt-BR window: " + ((@($script:StartupEnglish) | Select-Object -Unique) -join " | "))
}

if (-not $script:StartupShown) {
    throw "The WinTool window never reached its first painted frame."
}
if ([double]$script:StartupWhiteShare -ge 20) {
    throw ("The first painted frame is too white ({0}% near-white pixels). Shot: {1}" -f $script:StartupWhiteShare, $script:StartupShot)
}
Write-Output ("First painted frame is not white ({0}% near-white). Shot: {1}" -f $script:StartupWhiteShare, $script:StartupShot)

if ($script:StartupErrors.Count -gt 0) {
    throw ("Startup failed: " + ($script:StartupErrors -join "; "))
}

$firstMs = 0
if ($null -ne $script:WinToolStartupMarks -and $null -ne $script:WinToolStartupMarks["firstFrameMs"]) {
    $firstMs = [int]$script:WinToolStartupMarks["firstFrameMs"]
}
if ($firstMs -gt 2000) {
    throw ("First frame was {0} ms; the budget is 2000 ms." -f $firstMs)
}
# The target is 200 ms. Shared CI runners stall at random (224-411 ms seen on
# trivial handlers), so CI fails only past 600 ms and logs every gap over 200.
$gapBudget = 200
if ($env:GITHUB_ACTIONS -eq "true") { $gapBudget = 600 }
$over = @()
if ($null -ne $script:WinToolDispatcherGaps) {
    foreach ($gap in @($script:WinToolDispatcherGaps | Where-Object { $null -ne $_ -and [int]$_.GapMs -gt 200 })) {
        Write-Output ("Dispatcher gap over the 200 ms target: {0} ms during {1} at {2} ms; garbage collection {3} ms" -f [int]$gap.GapMs, [string]$gap.Work, [int]$gap.AtMs, $gap.GcMs)
    }
    $over = @($script:WinToolDispatcherGaps | Where-Object {
            if ($null -eq $_ -or [int]$_.GapMs -le $gapBudget) { return $false }
            $at = [int]$_.AtMs
            foreach ($window in $script:StartupHarness) {
                if ($at -ge [int]$window[0] -and $at -le ([int]$window[1] + 200)) { return $false }
            }
            return $true
        })
}
if ($over.Count -gt 0) {
    $worst = $over | Sort-Object { [int]$_.GapMs } -Descending | Select-Object -First 1
    throw ("Dispatcher gap of {0} ms during {1} at {2} ms; the budget is {3} ms." -f [int]$worst.GapMs, [string]$worst.Work, [int]$worst.AtMs, $gapBudget)
}
if ($null -eq $script:WinToolState -or $null -eq $script:WinToolState.Home) {
    throw "Home analysis did not start."
}
$hs = $script:WinToolState.Home
if ([string]$hs.Phase -ne "done" -or [int]$hs.Pending.Count -gt 0) {
    throw ("Home analysis did not finish (phase={0}, pending={1})." -f [string]$hs.Phase, @($hs.Pending).Count)
}
Write-Output "ShowDialog ran with theme warmup and did not crash."
exit 0
