# Copyright (c) 2026 Henrique
# SPDX-License-Identifier: MIT

function Initialize-WinToolUpdateView {
    $catalog = Get-WinToolUpdateCatalog
    $gpus = @(Get-WinToolGpuInfo)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($gpu in $gpus) {
        $vendor = Resolve-WinToolGpuVendor -Name ([string]$gpu.Name) -Vendor @(Get-WinToolNote -Object $catalog -Name "vendors" -Default @())
        $text = [string]$gpu.Name
        if (-not [string]::IsNullOrWhiteSpace([string]$gpu.DriverVersion)) {
            $text = "{0}  (driver {1})" -f $text, $gpu.DriverVersion
        }
        if ($null -ne $vendor) {
            $text = "{0}  -  {1}" -f $text, [string]$vendor.name
        }
        $lines.Add($text)
    }
    $summary = Get-WinToolText "msg.windows-did-not-report-a-graphics-adapter"
    if ($lines.Count -gt 0) {
        $summary = $lines -join [Environment]::NewLine
    }
    (Get-WinToolUi -Name "GpuSummary").Text = $summary

    $panel = Get-WinToolUi -Name "VendorLinks"
    $panel.Children.Clear()
    foreach ($vendor in @(Get-WinToolNote -Object $catalog -Name "vendors" -Default @())) {
        $button = New-Object System.Windows.Controls.Button
        $button.Content = Get-WinToolText "msg.n-downloads" ([string]$vendor.name)
        $button.Style = $script:WinToolWindow.FindResource("SecondaryButton")
        $button.Margin = [System.Windows.Thickness]::new(0, 0, 8, 8)
        $button.Tag = [string]$vendor.url
        $button.ToolTip = [string](Get-WinToolNote -Object $vendor -Name "note" -Default "")
        Register-WinToolUiEvent -Control $button -EventName "Click" -Name "Updates: vendor downloads" -Data ([string]$vendor.url) -Action {
            param($source, $eventData, $url)
            $null = $source, $eventData
            Open-WinToolUri -Uri $url
        }
        [void]$panel.Children.Add($button)
    }

    Initialize-WinToolUpdateModeView
    Add-WinToolAdminBadgeNear -Name "InstallScannedUpdates" -Place "Before" | Out-Null
    Add-WinToolAdminBadgeNear -Name "ApplyUpdateMode" -Place "Before" | Out-Null

    Register-WinToolUiEvent -Control (Get-WinToolUi -Name "ScanDrivers") -EventName "Click" -Name "Updates: scan" -Action { Invoke-WinToolScanClick }
    Register-WinToolUiEvent -Control (Get-WinToolUi -Name "OpenWindowsUpdate") -EventName "Click" -Name "Updates: open Windows Update" -Action { Open-WinToolUri -Uri "ms-settings:windowsupdate" }
    Register-WinToolUiEvent -Control (Get-WinToolUi -Name "OpenOptionalUpdates") -EventName "Click" -Name "Updates: open optional updates" -Action { Open-WinToolUri -Uri "ms-settings:windowsupdate-optionalupdates" }
    Register-WinToolUiEvent -Control (Get-WinToolUi -Name "InstallScannedUpdates") -EventName "Click" -Name "Updates: install scanned updates" -Action { Invoke-WinToolInstallUpdatesClick }
}

function Invoke-WinToolScanClick {
    if ($script:WinToolState.Busy) {
        Write-WinToolLog -Message (Get-WinToolText "drivers.scan.wait") -Level "warn"
        return
    }
    $criteria = "IsInstalled=0 and Type='Driver'"
    if ((Get-WinToolUi -Name "IncludeSoftwareUpdates").IsChecked -eq $true) {
        $criteria = "IsInstalled=0"
    }
    $script:WinToolState.UpdateCriteria = $criteria
    Sync-WinToolBusyState -Busy $true
    Sync-WinToolProgress -Value 0 -Text (Get-WinToolText "msg.scanning-windows-update") -Indeterminate $true
    Write-WinToolLog -Message (Get-WinToolText "msg.scanning-windows-update-this-can-take-a-few-minutes") -Level "info"
    $script:WinToolState.UpdateJob = Start-WinToolScriptJob -ScriptText (Get-WinToolUpdateSearchScript) -Argument @($criteria)
}

function Complete-WinToolUpdateScan {
    $job = $script:WinToolState.UpdateJob
    $ok = $false
    $errorMessage = ""
    $lines = @()
    if ($null -ne $job) {
        $ok = [bool]$job.Sync.Ok
        $errorMessage = [string]$job.Sync.Error
        $lines = @($job.Sync.Lines)
        Stop-WinToolThread -Job $job
    }
    $script:WinToolState.UpdateJob = $null
    if (-not $ok) {
        Sync-WinToolBusyState -Busy $false
        Sync-WinToolProgress -Value 0 -Text (Get-WinToolText "status.ready") -Indeterminate $false
        Write-WinToolLog -Message ((Get-WinToolText "msg.windows-update-scan-failed-n") -f $errorMessage) -Level "error"
        return
    }

    $list = Get-WinToolUi -Name "UpdateList"
    $list.Items.Clear()
    $records = New-Object System.Collections.Generic.List[object]
    foreach ($line in $lines) {
        $text = [string]$line
        $index = $text.IndexOf("`t")
        if ($index -lt 1) {
            continue
        }
        $kind = $text.Substring(0, $index)
        $title = $text.Substring($index + 1)
        $records.Add([pscustomobject]@{
            Kind = $kind
            Title = $title
        })
        [void]$list.Items.Add(("{0}   {1}" -f $kind, $title))
    }
    $script:WinToolState.Updates = $records.ToArray()
    $empty = Get-WinToolUi -Name "UpdateEmpty"
    if ($records.Count -eq 0) {
        $empty.Text = (Get-WinToolText "msg.windows-update-did-not-offer-anything-for-this-scan")
        $empty.Visibility = "Visible"
        Write-WinToolLog -Message (Get-WinToolText "msg.scan-finished-no-updates-were-offered") -Level "ok"
    }
    else {
        $empty.Visibility = "Collapsed"
        Write-WinToolLog -Message ((Get-WinToolText "msg.scan-finished-n-update-s-listed") -f $records.Count) -Level "ok"
    }
    Sync-WinToolBusyState -Busy $false
    Sync-WinToolProgress -Value 100 -Text (Get-WinToolText "status.scanFinished") -Indeterminate $false
}

function Invoke-WinToolInstallUpdatesClick {
    if ($script:WinToolState.Busy) {
        Write-WinToolLog -Message (Get-WinToolText "drivers.scan.wait") -Level "warn"
        return
    }
    $updates = @($script:WinToolState.Updates)
    if ($updates.Count -eq 0) {
        Write-WinToolLog -Message (Get-WinToolText "msg.scan-for-updates-before-installing-them") -Level "warn"
        return
    }
    $ok = Request-WinToolConfirmation -Message ((Get-WinToolText "msg.download-and-install-n-windows-update-item-s-the-pc-may-") -f $updates.Count) -Title (Get-WinToolText "msg.install-updates")
    if (-not $ok) {
        return
    }
    $titles = New-Object System.Collections.Generic.List[string]
    foreach ($item in $updates) {
        $titles.Add([string]$item.Title)
    }
    $criteria = [string]$script:WinToolState.UpdateCriteria
    if ([string]::IsNullOrWhiteSpace($criteria)) {
        $criteria = "IsInstalled=0 and Type='Driver'"
        if ((Get-WinToolUi -Name "IncludeSoftwareUpdates").IsChecked -eq $true) {
            $criteria = "IsInstalled=0"
        }
    }
    Sync-WinToolBusyState -Busy $true
    Sync-WinToolProgress -Value 0 -Text (Get-WinToolText "msg.installing-windows-updates") -Indeterminate $true
    Write-WinToolLog -Message (Get-WinToolText "msg.downloading-and-installing-the-scanned-updates") -Level "info"
    $script:WinToolState.InstallJob = Start-WinToolPrivilegedScriptJob -Factory "Get-WinToolUpdateInstallScript" -Argument @($criteria, ($titles -join "`n"))
}

function Complete-WinToolUpdateInstall {
    $job = $script:WinToolState.InstallJob
    $ok = $false
    $errorMessage = ""
    $count = 0
    $reboot = $false
    if ($null -ne $job) {
        $ok = [bool]$job.Sync.Ok
        $errorMessage = [string]$job.Sync.Error
        if ($null -ne $job.Sync.Count) { $count = [int]$job.Sync.Count }
        if ($null -ne $job.Sync.Reboot) { $reboot = [bool]$job.Sync.Reboot }
        Stop-WinToolThread -Job $job
    }
    $script:WinToolState.InstallJob = $null
    Sync-WinToolBusyState -Busy $false
    Sync-WinToolProgress -Value 0 -Text (Get-WinToolText "status.ready") -Indeterminate $false
    if (-not $ok) {
        Write-WinToolLog -Message ((Get-WinToolText "msg.update-install-failed-n") -f $errorMessage) -Level "error"
        return
    }
    if ($count -eq 0) {
        Write-WinToolLog -Message (Get-WinToolText "drivers.tool.install.none") -Level "warn"
        return
    }
    $script:WinToolState.Updates = @()
    (Get-WinToolUi -Name "UpdateList").Items.Clear()
    (Get-WinToolUi -Name "InstallScannedUpdates").IsEnabled = $false
    $empty = Get-WinToolUi -Name "UpdateEmpty"
    $empty.Text = ((Get-WinToolText "msg.installed-n-update-s-scan-again-to-check-for-more") -f $count)
    $empty.Visibility = "Visible"
    Write-WinToolLog -Message ((Get-WinToolText "msg.finished-installing-n-update-s") -f $count) -Level "ok"
    if ($reboot) {
        Write-WinToolLog -Message (Get-WinToolText "msg.windows-asked-for-a-restart-to-finish-the-updates") -Level "warn"
    }
}

function Initialize-WinToolUpdateModeView {
    $list = Get-WinToolUi -Name "UpdateModeList"
    $list.Children.Clear()
    $radios = New-Object System.Collections.Generic.List[object]
    foreach ($mode in (Get-WinToolUpdateMode)) {
        $radio = New-Object System.Windows.Controls.RadioButton
        $radio.GroupName = "WinToolUpdateMode"
        $radio.Tag = [string]$mode.id
        $radio.Margin = [System.Windows.Thickness]::new(0, 0, 0, 10)
        $content = New-Object System.Windows.Controls.StackPanel
        [void]$content.Children.Add((New-WinToolText -Text ([string]$mode.name) -Weight "SemiBold"))
        [void]$content.Children.Add((New-WinToolText -Text ([string]$mode.description) -Brush "BrushMuted" -Wrap -Margin ([System.Windows.Thickness]::new(0, 2, 0, 0))))
        $radio.Content = $content
        Register-WinToolUiEvent -Control $radio -EventName "Checked" -Name "Updates: pick mode" -Data ([string]$mode.id) -Action {
            param($source, $eventData, $modeId)
            $null = $source, $eventData
            Start-WinToolSurfaceTiming -Name ("Updates " + [string]$modeId)
            $script:WinToolState.UpdateMode = $modeId
        }
        [void]$list.Children.Add($radio)
        $radios.Add($radio)
    }
    $script:WinToolState.UpdateModeRadios = $radios.ToArray()
    Register-WinToolUiEvent -Control (Get-WinToolUi -Name "ApplyUpdateMode") -EventName "Click" -Name "Updates: apply mode" -Action {
        Invoke-WinToolUpdateModeClick -ModeId ([string]$script:WinToolState.UpdateMode)
    }
    Register-WinToolUiEvent -Control (Get-WinToolUi -Name "RevertUpdateMode") -EventName "Click" -Name "Updates: back to default" -Action {
        Invoke-WinToolUpdateModeClick -ModeId "default"
    }
    Sync-WinToolUpdateMode
}

function Sync-WinToolUpdateMode {
    $current = "default"
    if (Test-WinToolWindows) {
        $snapshot = Get-WinToolUpdateModeSnapshot
        $current = Resolve-WinToolUpdateMode -Values $snapshot.Values -Services $snapshot.Services
    }
    $label = Get-WinToolText "msg.custom-policies-set-outside-wintool"
    $mode = Find-WinToolUpdateMode -Id $current
    if ($null -ne $mode) {
        $label = [string]$mode.name
    }
    (Get-WinToolUi -Name "UpdateModeCurrent").Text = (Get-WinToolText "msg.current-mode-n" $label)
    $script:WinToolState.UpdateModeCurrent = $current
    $script:WinToolState.UpdateMode = $current
    foreach ($radio in @($script:WinToolState.UpdateModeRadios)) {
        $radio.IsChecked = ([string]$radio.Tag -eq $current)
    }
}

function Invoke-WinToolUpdateModeClick {
    param(
        [string]$ModeId
    )
    if ($script:WinToolState.Busy) {
        Write-WinToolLog -Message (Get-WinToolText "drivers.scan.wait") -Level "warn"
        return
    }
    $mode = $null
    if (-not [string]::IsNullOrWhiteSpace($ModeId)) {
        $mode = Find-WinToolUpdateMode -Id $ModeId
    }
    if ($null -eq $mode) {
        Write-WinToolLog -Message (Get-WinToolText "msg.pick-an-update-mode-first") -Level "warn"
        return
    }
    $message = (Get-WinToolText "msg.set-windows-update-to-n-n") -f [string]$mode.name, [string]$mode.description
    if ($ModeId -eq "disabled") {
        $message += "`n`n" + (Get-WinToolText "msg.this-is-not-recommended-use-back-to-default")
    }
    $ok = Request-WinToolConfirmation -Message $message -Title (Get-WinToolText "ui.t.update-mode.Text")
    if (-not $ok) {
        return
    }
    $steps = @(Get-WinToolUpdateModePlan -ModeId $ModeId)
    Invoke-WinToolPlanAsync -Step $steps -DoneMessage (Get-WinToolText "msg.windows-update-mode-set-to-n" $mode.name) -AfterDone "Sync-WinToolUpdateMode"
}
