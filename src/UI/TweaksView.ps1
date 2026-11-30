# Copyright (c) 2026 Henrique
# SPDX-License-Identifier: MIT

function Initialize-WinToolTweakView {
    $catalog = Get-WinToolTweakCatalog
    $presetPanel = Get-WinToolUi -Name "TweakPresets"
    $presetPanel.Children.Clear()
    foreach ($preset in @(Get-WinToolNote -Object $catalog -Name "presets" -Default @())) {
        $button = New-Object System.Windows.Controls.Button
        $button.Content = [string]$preset.name
        $button.Style = $script:WinToolWindow.FindResource("ChipButton")
        $button.ToolTip = [string](Get-WinToolNote -Object $preset -Name "description" -Default "")
        Register-WinToolUiEvent -Control $button -EventName "Click" -Name "Tweaks: preset" -Data $preset -Action {
            param($source, $eventData, $boundPreset)
            $null = $source, $eventData
            Start-WinToolSurfaceTiming -Name ("Tweaks " + [string]$boundPreset.name)
            Select-WinToolPreset -Preset $boundPreset
        }
        Add-WinToolBusyControl -Control $button
        [void]$presetPanel.Children.Add($button)
    }

    $hostPanel = Get-WinToolUi -Name "TweakCategories"
    foreach ($column in @($hostPanel.Children)) { $column.Children.Clear() }
    $hostPanel.Children.Clear()
    $hostPanel.ColumnDefinitions.Clear()
    $script:WinToolState.TweakRows = @()
    $script:WinToolState.TweakGroups = @()
    $script:WinToolState.TweakStateRead = $false
    # A read still running belongs to the old rows.
    $script:WinToolState.TweakStateGeneration = [int]$script:WinToolState.TweakStateGeneration + 1
    $script:WinToolState.TweakQueue = $null
    $groups = @{}
    $order = New-Object System.Collections.Generic.List[string]
    foreach ($tweak in @(Get-WinToolNote -Object $catalog -Name "tweaks" -Default @())) {
        $categoryName = [string](Get-WinToolNote -Object $tweak -Name "category" -Default (Get-WinToolText "msg.other"))
        if ([string]::IsNullOrWhiteSpace($categoryName)) {
            $categoryName = Get-WinToolText "msg.other"
        }
        if (-not $groups.ContainsKey($categoryName)) {
            $groups[$categoryName] = New-Object System.Collections.Generic.List[object]
            [void]$order.Add($categoryName)
        }
        [void]$groups[$categoryName].Add($tweak)
    }

    # ToArray() keeps this on object[], which Windows PowerShell 5.1 can enumerate.
    # @() around a generic list throws "Argument types do not match" on 5.1.
    foreach ($categoryName in $order.ToArray()) {
        $piece = New-WinToolTweakCard -Title $categoryName
        $card = $piece.Card
        $stack = $piece.Stack
        $count = $piece.Count
        $rows = @()
        foreach ($tweak in $groups[$categoryName].ToArray()) {
            $row = New-WinToolTweakRow -Tweak $tweak -CategoryName $categoryName
            [void]$stack.Children.Add($row.Panel)
            $rows += $row
            $script:WinToolState.TweakRows += $row
        }
        $pieces = New-Object System.Collections.Generic.List[object]
        $pieces.Add($piece)
        $script:WinToolState.TweakGroups += [pscustomobject]@{
            Name = $categoryName
            Card = $card
            Count = $count
            Rows = $rows
            Pieces = $pieces
        }
    }
    Update-WinToolTweakCount
    Update-WinToolTweakLayout -Width 992

    Register-WinToolUiEvent -Control (Get-WinToolUi -Name "TweakSearch") -EventName "TextChanged" -Name "Tweaks: search" -Action {
        Start-WinToolSurfaceTiming -Name "Tweaks search"
        Sync-WinToolSearchHint -BoxName "TweakSearch" -HintName "TweakSearchHint"
        Update-WinToolTweakFilter
    }
    Register-WinToolUiEvent -Control (Get-WinToolUi -Name "ViewTweaks") -EventName "SizeChanged" -Name "Tweaks: layout" -Action {
        Update-WinToolTweakLayout -Width (Get-WinToolTweakWidth)
    }
    Register-WinToolUiEvent -Control (Get-WinToolUi -Name "TweakScroll") -EventName "SizeChanged" -Name "Tweaks: layout (list)" -Action {
        Update-WinToolTweakLayout -Width (Get-WinToolTweakWidth)
    }
    # The state read starts from the nav follow-up after the page is drawn
    # (Complete-WinToolNavFollowUp); starting its runspace inside the click
    # delayed the first frame of the Tweaks page.
}

function New-WinToolTweakCard {
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [switch]$Continued
    )
    # A category card: title and "X of Y on" at the top, then the rows. A
    # long category can carry on in a second card ("... (continued)").
    $card = New-Object System.Windows.Controls.Border
    $card.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "BrushCard")
    $card.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, "BrushLine")
    $card.BorderThickness = [System.Windows.Thickness]::new(1)
    $card.CornerRadius = [System.Windows.CornerRadius]::new(8)
    $card.Padding = [System.Windows.Thickness]::new(14, 0, 14, 12)
    $card.Margin = [System.Windows.Thickness]::new(0, 0, 0, 12)
    $stack = New-Object System.Windows.Controls.StackPanel
    $header = New-Object System.Windows.Controls.Grid
    $header.Height = 44
    $header.ColumnDefinitions.Add((New-WinToolColumn))
    $header.ColumnDefinitions.Add((New-WinToolColumn -Auto))
    $text = $Title
    if ($Continued) { $text = $Title + " (continued)" }
    $titleText = New-WinToolText -Text $text -Weight "SemiBold"
    $titleText.VerticalAlignment = "Center"
    $titleText.TextTrimming = "CharacterEllipsis"
    $titleText.Margin = [System.Windows.Thickness]::new(2, 0, 8, 0)
    if ($Continued) { $titleText.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "BrushMuted") }
    [void]$header.Children.Add($titleText)
    $count = New-WinToolText -Text " " -Brush "BrushMuted"
    $count.VerticalAlignment = "Center"
    $count.Margin = [System.Windows.Thickness]::new(0, 0, 2, 0)
    [System.Windows.Controls.Grid]::SetColumn($count, 1)
    [void]$header.Children.Add($count)
    [void]$stack.Children.Add($header)
    $card.Child = $stack
    return [pscustomobject]@{ Card = $card; Stack = $stack; Count = $count }
}

function Get-WinToolTweakMasonryPlan {
    param(
        [int[]]$Rows,
        [int]$Columns
    )
    # Plans the Tweaks columns. $Rows holds the visible rows of each category
    # in catalog order. A category much taller than its share is split into
    # continuation cards, then the tallest pieces go first into the shortest
    # column, so the columns end at about the same height. Inside a column
    # the pieces keep the catalog order.
    if ($Columns -lt 1) { $Columns = 1 }
    $pieces = New-Object System.Collections.Generic.List[object]
    $total = 0.0
    for ($i = 0; $i -lt $Rows.Count; $i++) {
        if ($Rows[$i] -gt 0) { $total += (Get-WinToolTweakCardHeight -Rows $Rows[$i]) }
    }
    $target = $total / $Columns
    for ($i = 0; $i -lt $Rows.Count; $i++) {
        $count = $Rows[$i]
        if ($count -le 0) { continue }
        $parts = 1
        $height = Get-WinToolTweakCardHeight -Rows $count
        if ($Columns -ge 2 -and $count -ge 8 -and $height -gt ($target * 1.15)) {
            $parts = [int][Math]::Ceiling($height / $target)
            $parts = [Math]::Min($parts, [Math]::Min($Columns, [int][Math]::Floor($count / 4)))
            if ($parts -lt 1) { $parts = 1 }
        }
        $start = 0
        for ($part = 0; $part -lt $parts; $part++) {
            $size = [int][Math]::Floor($count / $parts)
            if ($part -lt ($count % $parts)) { $size++ }
            $pieces.Add([pscustomobject]@{ Group = $i; Part = $part; Start = $start; Count = $size; Height = (Get-WinToolTweakCardHeight -Rows $size); Column = -1; Order = $pieces.Count })
            $start += $size
        }
    }
    $heights = New-Object double[] $Columns
    $sorted = @($pieces.ToArray() | Sort-Object -Property @{ Expression = { $_.Height }; Descending = $true }, @{ Expression = { $_.Order }; Descending = $false })
    foreach ($piece in $sorted) {
        $shortest = 0
        for ($c = 1; $c -lt $Columns; $c++) {
            if ($heights[$c] -lt $heights[$shortest]) { $shortest = $c }
        }
        $piece.Column = $shortest
        $heights[$shortest] += $piece.Height
    }
    return [pscustomobject]@{
        Pieces = @($pieces.ToArray() | Sort-Object -Property Column, Order)
        Heights = $heights
    }
}

function Get-WinToolTweakCardHeight {
    param([int]$Rows)
    # Header 44, 36 per row, 12 bottom padding, 12 gap below the card.
    return (44 + 36 * $Rows + 12 + 12)
}

function New-WinToolTweakRow {
    param(
        $Tweak,
        [string]$CategoryName
    )
    # One 36 px line: a green (Safe) or amber (Caution) dot, the name, an
    # info mark with the details, and an on/off switch that changes Windows
    # right away.
    $panel = New-Object System.Windows.Controls.Border
    $panel.BorderThickness = [System.Windows.Thickness]::new(0, 1, 0, 0)
    $panel.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, "BrushLine")
    $panel.Height = 36
    $panel.Background = [System.Windows.Media.Brushes]::Transparent
    $grid = New-Object System.Windows.Controls.Grid
    $grid.ColumnDefinitions.Add((New-WinToolColumn -Auto))
    $grid.ColumnDefinitions.Add((New-WinToolColumn))
    $grid.ColumnDefinitions.Add((New-WinToolColumn -Auto))
    $grid.ColumnDefinitions.Add((New-WinToolColumn -Auto))
    $grid.ColumnDefinitions.Add((New-WinToolColumn -Auto))

    $risk = [string](Get-WinToolNote -Object $Tweak -Name "risk" -Default "safe")
    $dot = New-Object System.Windows.Shapes.Ellipse
    $dot.Width = 8
    $dot.Height = 8
    $dot.VerticalAlignment = "Center"
    $dot.Margin = [System.Windows.Thickness]::new(3, 0, 10, 0)
    if ($risk -eq "caution") {
        $dot.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, "BrushWarn")
        $dot.ToolTip = (Get-WinToolText "msg.caution-read-the-details-before-turning-this-on")
    }
    else {
        $dot.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, "BrushOk")
        $dot.ToolTip = Get-WinToolText "ui.t.safe.Text"
    }
    [void]$grid.Children.Add($dot)

    $name = New-WinToolText -Text ([string]$Tweak.name)
    $name.TextTrimming = "CharacterEllipsis"
    $name.VerticalAlignment = "Center"
    $name.Margin = [System.Windows.Thickness]::new(0, 0, 6, 0)
    $name.ToolTip = [string]$Tweak.name
    [System.Windows.Controls.Grid]::SetColumn($name, 1)
    [void]$grid.Children.Add($name)

    $info = New-Object System.Windows.Controls.TextBlock
    $info.Text = [string][char]0xE946
    $info.FontFamily = [System.Windows.Media.FontFamily]::new("Segoe MDL2 Assets")
    $info.VerticalAlignment = "Center"
    $info.Margin = [System.Windows.Thickness]::new(0, 0, 10, 0)
    $info.Cursor = [System.Windows.Input.Cursors]::Help
    $info.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "BrushHint")
    $info.ToolTip = [string]$Tweak.description
    [System.Windows.Controls.ToolTipService]::SetInitialShowDelay($info, 150)
    [System.Windows.Controls.Grid]::SetColumn($info, 2)
    [void]$grid.Children.Add($info)

    if (Test-WinToolTweakNeedsAdmin -Tweak $Tweak) {
        $adminBadge = New-WinToolAdminBadge -Margin ([System.Windows.Thickness]::new(0, 0, 8, 0))
        [System.Windows.Controls.Grid]::SetColumn($adminBadge, 3)
        [void]$grid.Children.Add($adminBadge)
    }

    $toggle = New-Object System.Windows.Controls.CheckBox
    $toggle.Style = $script:WinToolWindow.FindResource("SwitchToggle")
    $toggle.VerticalAlignment = "Center"
    $toggle.Margin = [System.Windows.Thickness]::new(0, 0, 2, 0)
    $toggle.IsChecked = $false
    $toggle.ToolTip = Get-WinToolText "msg.off"
    [System.Windows.Automation.AutomationProperties]::SetName($toggle, [string]$Tweak.name)
    [System.Windows.Controls.Grid]::SetColumn($toggle, 4)
    [void]$grid.Children.Add($toggle)
    $panel.Child = $grid

    $search = (@([string]$Tweak.name, [string]$Tweak.description, [string]$Tweak.id, $CategoryName) -join " ")
    $row = [pscustomobject]@{
        Id = [string]$Tweak.id
        SearchText = $search
        Panel = $panel
        Checkbox = $toggle
        Tweak = $Tweak
        State = "unknown"
        Touched = $false
    }
    Register-WinToolUiEvent -Control $toggle -EventName "Click" -Name "Tweaks: switch" -Data $row -Action {
        param($source, $eventData, $boundRow)
        $null = $source, $eventData
        Invoke-WinToolTweakToggle -Row $boundRow
    }
    Add-WinToolBusyControl -Control $toggle
    return $row
}

function Get-WinToolTweakWidth {
    # ActualWidth is current inside SizeChanged (ViewportWidth can still hold
    # the size from before the window was maximized). Room for the 10 px
    # scroll bar is always kept so the column count does not flip.
    $scroll = Get-WinToolUi -Name "TweakScroll"
    if ($null -ne $scroll -and $scroll.ActualWidth -gt 0) {
        return ([double]$scroll.ActualWidth - 10)
    }
    return ((Get-WinToolUi -Name "ViewTweaks").ActualWidth - 50)
}

function Get-WinToolTweakLayoutSignature {
    param([int]$Columns)
    # Column count plus one bit per row. A filter that shows the same number
    # of rows but different rows still rebuilds; an unchanged page does not.
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append([string]$Columns)
    foreach ($group in @($script:WinToolState.TweakGroups)) {
        foreach ($row in @($group.Rows)) {
            if ($row.Panel.Visibility -eq "Visible") { [void]$builder.Append("1") }
            else { [void]$builder.Append("0") }
        }
        [void]$builder.Append("|")
    }
    return $builder.ToString()
}

function Update-WinToolTweakLayout {
    param(
        [double]$Width
    )
    # Masonry: as many columns as fit at 316 px (3 at 1280, 4 at 1920), long
    # categories split into continuation cards, tallest pieces placed first
    # in the shortest column (Get-WinToolTweakMasonryPlan).
    if ($Width -le 0) {
        return
    }
    $columns = Get-WinToolColumnCount -Width $Width -MinWidth 316 -Gap 12
    $script:WinToolState.TweakWidth = $Width
    $script:WinToolState.TweakColumns = $columns
    $script:WinToolState.TweakTwoColumns = ($columns -gt 1)
    $grid = Get-WinToolUi -Name "TweakCategories"
    $signature = Get-WinToolTweakLayoutSignature -Columns $columns
    if ($signature -eq [string]$script:WinToolState.TweakLayoutSignature -and $grid.Children.Count -gt 0) {
        return
    }
    $script:WinToolState.TweakLayoutSignature = $signature
    foreach ($column in @($grid.Children)) { $column.Children.Clear() }
    $grid.Children.Clear()
    $grid.ColumnDefinitions.Clear()
    $panels = New-Object System.Collections.Generic.List[object]
    for ($index = 0; $index -lt $columns; $index++) {
        if ($index -gt 0) {
            $gap = New-Object System.Windows.Controls.ColumnDefinition
            $gap.Width = [System.Windows.GridLength]::new(12)
            $grid.ColumnDefinitions.Add($gap)
        }
        $grid.ColumnDefinitions.Add((New-WinToolColumn))
        $panel = New-Object System.Windows.Controls.StackPanel
        [System.Windows.Controls.Grid]::SetColumn($panel, $grid.ColumnDefinitions.Count - 1)
        [void]$grid.Children.Add($panel)
        $panels.Add($panel)
    }
    $groups = @($script:WinToolState.TweakGroups)
    $sizes = New-Object int[] $groups.Count
    for ($g = 0; $g -lt $groups.Count; $g++) {
        if ($groups[$g].Card.Visibility -eq "Visible") {
            $sizes[$g] = @($groups[$g].Rows | Where-Object { $_.Panel.Visibility -eq "Visible" }).Count
        }
    }
    $plan = Get-WinToolTweakMasonryPlan -Rows $sizes -Columns $columns
    $script:WinToolState.TweakColumnHeights = $plan.Heights

    for ($g = 0; $g -lt $groups.Count; $g++) {
        $group = $groups[$g]
        $mine = @($plan.Pieces | Where-Object { $_.Group -eq $g } | Sort-Object -Property Part)
        while ($group.Pieces.Count -lt [Math]::Max(1, $mine.Count)) {
            $group.Pieces.Add((New-WinToolTweakCard -Title ([string]$group.Name) -Continued))
        }
        # Move every row back into the right piece; hidden (filtered) rows
        # travel with the visible row before them.
        foreach ($row in @($group.Rows)) {
            $parent = $row.Panel.Parent
            if ($null -ne $parent) { $parent.Children.Remove($row.Panel) }
        }
        $partIndex = 0
        $seen = 0
        foreach ($row in @($group.Rows)) {
            if ($row.Panel.Visibility -eq "Visible") {
                while ($partIndex -lt ($mine.Count - 1) -and $seen -ge ($mine[$partIndex].Start + $mine[$partIndex].Count)) { $partIndex++ }
                $seen++
            }
            [void]$group.Pieces[$partIndex].Stack.Children.Add($row.Panel)
        }
        for ($p = 1; $p -lt $group.Pieces.Count; $p++) {
            if ($p -lt $mine.Count) { $group.Pieces[$p].Card.Visibility = "Visible" }
            else { $group.Pieces[$p].Card.Visibility = "Collapsed" }
        }
    }
    foreach ($piece in @($plan.Pieces)) {
        [void]$panels[[int]$piece.Column].Children.Add($groups[[int]$piece.Group].Pieces[[int]$piece.Part].Card)
    }
}

function Get-WinToolTweakCardColumn {
    param($Group)
    # Which masonry column (0, 1, 2...) holds a category card.
    $parent = $Group.Card.Parent
    if ($null -eq $parent) { return -1 }
    return [int]([System.Windows.Controls.Grid]::GetColumn($parent) / 2)
}

function Update-WinToolTweakCount {
    foreach ($group in @($script:WinToolState.TweakGroups)) {
        $on = @($group.Rows | Where-Object { $_.Checkbox.IsChecked -eq $true }).Count
        $group.Count.Text = ((Get-WinToolText "msg.n-of-n-on") -f $on, @($group.Rows).Count)
    }
}

function Sync-WinToolTweakToggleTip {
    param($Row)
    if ($Row.State -eq "unknown") {
        $Row.Checkbox.ToolTip = (Get-WinToolText "msg.wintool-cannot-read-this-setting-so-it-shows-as-off-turn")
        $Row.Checkbox.Opacity = 0.6
    }
    elseif ($Row.Checkbox.IsChecked -eq $true) {
        $Row.Checkbox.ToolTip = (Get-WinToolText "msg.on-turn-off-to-undo")
        $Row.Checkbox.ClearValue([System.Windows.UIElement]::OpacityProperty)
    }
    else {
        $Row.Checkbox.ToolTip = (Get-WinToolText "msg.off-turn-on-to-apply")
        $Row.Checkbox.ClearValue([System.Windows.UIElement]::OpacityProperty)
    }
}

function Update-WinToolTweakState {
    # Reads every tweak's current state from Windows and sets the switches.
    # A newer read wins over a background read that was already running.
    $script:WinToolState.TweakStateGeneration = [int]$script:WinToolState.TweakStateGeneration + 1
    # With no rows yet there is nothing read; a later read must still run.
    $script:WinToolState.TweakStateRead = (@($script:WinToolState.TweakRows).Count -gt 0)
    $probe = Get-WinToolTweakProbe
    $unknown = 0
    foreach ($row in @($script:WinToolState.TweakRows)) {
        $state = "unknown"
        if (Test-WinToolWindows) {
            $state = Get-WinToolTweakState -Tweak $row.Tweak -Probe $probe
        }
        if ($state -eq "unknown") { $unknown++ }
        Set-WinToolTweakToggleState -Row $row -State $state
        Sync-WinToolTweakToggleTip -Row $row
    }
    Update-WinToolTweakCount
    Write-WinToolLog -Message ((Get-WinToolText "msg.tweaks-read-the-current-state-of-n-tweaks-n-could-not-be") -f @($script:WinToolState.TweakRows).Count, $unknown) -Level "info" -Diagnostic
}

function Get-WinToolTweakStatePayload {
    # The steps only. The background read never touches the live row objects.
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($row in @($script:WinToolState.TweakRows)) {
        $steps = @()
        try {
            $steps = @(Get-WinToolTweakStep -Tweak $row.Tweak -Direction "Apply")
        }
        catch {
            $steps = @()
        }
        $packed = New-Object System.Collections.Generic.List[object]
        foreach ($step in $steps) {
            $packages = @()
            if ($null -ne $step.Packages) {
                $packages = @($step.Packages | ForEach-Object { [string]$_ })
            }
            $packed.Add(@{
                Type = [string]$step.Type
                Path = [string]$step.Path
                Name = [string]$step.Name
                Value = [string]$step.Value
                Kind = [string]$step.Kind
                Operation = [string]$step.Operation
                TaskPath = [string]$step.TaskPath
                TaskName = [string]$step.TaskName
                State = [string]$step.State
                StartupType = [string]$step.StartupType
                Packages = $packages
            })
        }
        $list.Add(@{ Id = [string]$row.Id; Steps = @($packed.ToArray()) })
    }
    return ,$list.ToArray()
}

function Start-WinToolTweakStateRead {
    # The click must not wait on the registry, services, tasks, or Appx.
    if ($script:WinToolState.TweakStateRead) { return }
    if ($null -ne $script:WinToolTweakProbeOverride) {
        Update-WinToolTweakState
        return
    }
    if ($null -ne $script:WinToolState.TweakStateJob) { return }
    if ($script:WinToolHomeNoJobs) { return }
    if (-not (Test-WinToolWindows)) {
        $script:WinToolState.TweakStateRead = $true
        return
    }
    # Before the Tweaks rows exist there is nothing to read. Marking the read
    # as done here left every switch unknown ("state of 0 tweaks").
    if (@($script:WinToolState.TweakRows).Count -eq 0) { return }
    $payload = Get-WinToolTweakStatePayload
    $generation = [int]$script:WinToolState.TweakStateGeneration
    $job = Start-WinToolScriptJob -ScriptText (Get-WinToolTweakStateJobScript) -Argument @(,$payload)
    $job | Add-Member -NotePropertyName Generation -NotePropertyValue $generation
    $script:WinToolState.TweakStateJob = $job
}

function Complete-WinToolTweakStateRead {
    Complete-WinToolTweakStateReadResult
    $pending = $script:WinToolState.HomeTweakFixPending
    if ($null -eq $pending -or $null -ne $script:WinToolState.TweakStateJob) { return }
    $script:WinToolState.HomeTweakFixPending = $null
    if ($script:WinToolState.TweakStateRead) {
        $null = Start-WinToolHomeTweakFix -NoConfirm:([bool]$pending.NoConfirm)
        return
    }
    # The read failed: give the Home row back instead of waiting forever.
    $hs = $script:WinToolState.Home
    if ($null -ne $hs) {
        $hs.Pending.Remove("tweaks")
        $hs.Phase = "done"
        Sync-WinToolHomeTweakRow
        Sync-WinToolHomeHeader
    }
}

function Complete-WinToolTweakStateReadResult {
    $job = $script:WinToolState.TweakStateJob
    if ($null -eq $job) { return }
    $generation = 0
    if ($null -ne $job.PSObject.Properties["Generation"]) { $generation = [int]$job.Generation }
    $ok = [bool]$job.Sync.Ok
    $errorText = [string]$job.Sync.Error
    $lines = [string]$job.Sync.Lines
    Stop-WinToolThread -Job $job
    $script:WinToolState.TweakStateJob = $null
    if ($generation -ne [int]$script:WinToolState.TweakStateGeneration) {
        if ([string]$script:WinToolState.ActiveView -in @("Tweaks", "Config")) { Start-WinToolTweakStateRead }
        return
    }
    if ($script:WinToolState.TweakStateRead) { return }
    if (@($script:WinToolState.TweakRows).Count -eq 0) { return }
    if (-not $ok) {
        Write-WinToolLog -Message ((Get-WinToolText "msg.tweaks-could-not-read-the-current-state-n") -f $errorText) -Level "warn" -Diagnostic
        return
    }
    $map = @{}
    foreach ($line in @($lines -split "`n")) {
        $tab = $line.IndexOf("`t")
        if ([string]::IsNullOrWhiteSpace($line) -or $tab -lt 1) { continue }
        $map[$line.Substring(0, $tab)] = $line.Substring($tab + 1)
    }
    $unknown = 0
    foreach ($row in @($script:WinToolState.TweakRows)) {
        $state = "unknown"
        if ($map.ContainsKey([string]$row.Id)) { $state = [string]$map[[string]$row.Id] }
        if ($state -ne "on" -and $state -ne "off") { $state = "unknown" }
        if ($state -eq "unknown") { $unknown++ }
        if ($row.Touched) { continue }
        Set-WinToolTweakToggleState -Row $row -State $state
        Sync-WinToolTweakToggleTip -Row $row
    }
    $script:WinToolState.TweakStateRead = $true
    Update-WinToolTweakCount
    Write-WinToolLog -Message ((Get-WinToolText "msg.tweaks-read-the-current-state-of-n-tweaks-n-could-not-be") -f @($script:WinToolState.TweakRows).Count, $unknown) -Level "info" -Diagnostic
    if ([string]$script:WinToolState.ActiveView -eq "Config") {
        Update-WinToolProfileSummary
    }
}

function Invoke-WinToolTweakToggle {
    param(
        [Parameter(Mandatory = $true)]$Row
    )
    $wantOn = ($Row.Checkbox.IsChecked -eq $true)
    if ($script:WinToolState.Busy -or $null -ne $script:WinToolState.TweakQueue) {
        $Row.Checkbox.IsChecked = (-not $wantOn)
        Write-WinToolLog -Message (Get-WinToolText "drivers.scan.wait") -Level "warn"
        return
    }
    $direction = "Apply"
    if (-not $wantOn) {
        $direction = "Undo"
        if ($null -eq (Get-WinToolNote -Object $Row.Tweak -Name "undo")) {
            $Row.Checkbox.IsChecked = $true
            Write-WinToolLog -Message ((Get-WinToolText "msg.n-has-no-undo") -f [string]$Row.Tweak.name) -Level "warn"
            return
        }
    }
    $Row.Touched = $true
    Start-WinToolTweakQueue -Item @([pscustomobject]@{ Row = $Row; Direction = $direction; Previous = (-not $wantOn) })
}

function Start-WinToolTweakQueue {
    # Switches stay disabled while they run. The first change of the session
    # waits for a restore point.
    param(
        [object[]]$Item
    )
    $items = @($Item)
    if ($items.Count -eq 0) {
        return
    }
    $needsHelper = $false
    foreach ($entry in $items) {
        if (Test-WinToolTweakNeedsAdmin -Tweak $entry.Row.Tweak) {
            $needsHelper = $true
            break
        }
    }
    if ($needsHelper -and -not (Test-WinToolAdministrator)) {
        if (-not (Request-WinToolElevatedHelper)) {
            foreach ($entry in $items) {
                $entry.Row.Checkbox.IsChecked = [bool]$entry.Previous
            }
            return
        }
    }
    foreach ($entry in $items) {
        $entry.Row.Checkbox.IsEnabled = $false
    }
    $script:WinToolState.TweakQueue = $items
    if ($script:WinToolState.RestorePointDone) {
        Complete-WinToolTweakQueue
        return
    }
    Sync-WinToolBusyState -Busy $true
    foreach ($entry in $items) {
        $entry.Row.Checkbox.IsEnabled = $false
    }
    Sync-WinToolProgress -Value 0 -Text (Get-WinToolText "drivers.restore.progress") -Indeterminate $true
    Write-WinToolLog -Message (Get-WinToolText "msg.creating-a-restore-point-before-the-first-change-this-ca") -Level "info"
    $script:WinToolState.RestoreJob = Start-WinToolRestorePointJob -Description (Get-WinToolText "msg.wintool-before-tweaks")
}

function Complete-WinToolRestorePoint {
    param(
        [bool]$Ok,
        [string]$ErrorMessage
    )
    if ($null -ne $script:WinToolState.DriverPending) {
        Complete-WinToolDriverRestore -Ok $Ok -ErrorMessage $ErrorMessage
        return
    }
    if (-not $Ok) {
        Write-WinToolLog -Message (Get-WinToolText "msg.restore-point-was-not-created-n" $ErrorMessage) -Level "warn" -Diagnostic
        $continue = Request-WinToolConfirmation -Message ((Get-WinToolText "drivers.restore.missing") -f $ErrorMessage) -Title (Get-WinToolText "drivers.restore.title")
        if (-not $continue) {
            foreach ($entry in @($script:WinToolState.TweakQueue)) {
                $entry.Row.Checkbox.IsChecked = [bool]$entry.Previous
            }
            $script:WinToolState.TweakQueue = $null
            Sync-WinToolBusyState -Busy $false
            Sync-WinToolProgress -Value 0 -Text (Get-WinToolText "status.ready") -Indeterminate $false
            Update-WinToolTweakCount
            Write-WinToolLog -Message (Get-WinToolText "msg.tweaks-were-not-changed") -Level "warn"
            return
        }
        Write-WinToolLog -Message (Get-WinToolText "drivers.restore.continue") -Level "warn" -Diagnostic
    }
    else {
        Write-WinToolLog -Message (Get-WinToolText "drivers.restore.created") -Level "ok" -Diagnostic
    }
    $script:WinToolState.RestorePointDone = $true
    Sync-WinToolBusyState -Busy $false
    Complete-WinToolTweakQueue
}

function Complete-WinToolTweakQueue {
    $items = @($script:WinToolState.TweakQueue)
    $script:WinToolState.TweakQueue = $null
    if ($items.Count -eq 0) {
        return
    }
    # Services, scheduled tasks and Store apps can take minutes. They run in a
    # background runspace so the window keeps answering. Tests that swap in
    # their own runner or probe keep the direct path.
    if ($null -eq $script:WinToolTweakRunnerOverride -and $null -eq $script:WinToolTweakProbeOverride -and (Test-WinToolWindows) -and $null -ne $script:WinToolWindow) {
        Start-WinToolTweakApplyJob -Item $items
        return
    }
    Complete-WinToolTweakQueueNow -Item $items
}

function Get-WinToolTweakApplyScript {
    return @'
param($Sync, $Work, $Send, $Client)
$ErrorActionPreference = "Stop"
$log = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
$Sync.Log = $log
$script:WinToolHelperLogCallback = { param($Text, $Level) $log.Enqueue(@([string]$Text, [string]$Level)) }
$results = [System.Collections.Generic.List[object]]::new()
try {
    $probe = Get-WinToolTweakProbe
    foreach ($item in @($Work)) {
        try {
            if ([bool]$item.Helper) {
                $reply = & ([scriptblock]::Create([string]$Send)) $Client "invoke-tweak" @{ tweakId = [string]$item.Tweak.id; direction = [string]$item.Direction } 900
                foreach ($entry in @($reply.Logs)) {
                    if ($null -ne $entry) { $log.Enqueue(@([string]$entry.Message, [string]$entry.Level)) }
                }
                if (-not [bool]$reply.Ok) { throw ([string]$reply.Message) }
            }
            else {
                Invoke-WinToolTweakChange -Tweak $item.Tweak -Direction ([string]$item.Direction) -RestartExplorer $false
            }
            $state = "unknown"
            try { $state = [string](Get-WinToolTweakState -Tweak $item.Tweak -Probe $probe) } catch { $state = "unknown" }
            $results.Add(@{ Ok = $true; State = $state; Error = "" })
        }
        catch {
            $results.Add(@{ Ok = $false; State = "unknown"; Error = $_.Exception.Message })
        }
    }
    $Sync.Ok = $true
}
catch {
    $Sync.Error = $_.Exception.Message
}
finally {
    $Sync.Results = $results.ToArray()
    $script:WinToolHelperLogCallback = $null
    $Sync.Done = $true
}
'@
}

function Start-WinToolTweakApplyJob {
    param([object[]]$Item)
    $admin = Test-WinToolAdministrator
    $work = New-Object System.Collections.Generic.List[object]
    foreach ($entry in @($Item)) {
        $work.Add(@{
                Tweak     = $entry.Row.Tweak
                Direction = [string]$entry.Direction
                Helper    = ((-not $admin) -and (Test-WinToolTweakNeedsAdmin -Tweak $entry.Row.Tweak))
            })
    }
    # A non-empty queue keeps other switches from starting a second run.
    $script:WinToolState.TweakQueue = @($Item)
    Sync-WinToolBusyState -Busy $true
    Sync-WinToolProgress -Value 0 -Text (Get-WinToolText "msg.applying-the-tweak-changes") -Indeterminate $true
    $job = Start-WinToolScriptJob -ScriptText (Get-WinToolTweakApplyScript) -Argument @($work.ToArray(), (Get-WinToolHelperIsolatedSendScript), $script:WinToolHelperClient)
    $job | Add-Member -NotePropertyName Item -NotePropertyValue @($Item)
    $script:WinToolState.TweakApplyJob = $job
}

function Sync-WinToolTweakApplyLog {
    $job = $script:WinToolState.TweakApplyJob
    if ($null -eq $job -or $null -eq $job.Sync.Log) { return }
    $entry = $null
    $count = 0
    while ($count -lt 50 -and $job.Sync.Log.TryDequeue([ref]$entry)) {
        $count++
        $level = [string]$entry[1]
        if ($level -notin @("info", "ok", "warn", "error")) { $level = "info" }
        Write-WinToolLog -Message ([string]$entry[0]) -Level $level
    }
}

function Complete-WinToolTweakApplyJob {
    $job = $script:WinToolState.TweakApplyJob
    if ($null -eq $job) { return }
    Sync-WinToolTweakApplyLog
    if ($null -ne $job.Sync.Log -and -not $job.Sync.Log.IsEmpty) { return }
    $script:WinToolState.TweakApplyJob = $null
    $items = @($job.Item)
    $results = @($job.Sync.Results)
    $failure = [string]$job.Sync.Error
    Stop-WinToolThread -Job $job
    $script:WinToolState.TweakQueue = $null
    $needsExplorer = $false
    for ($index = 0; $index -lt $items.Count; $index++) {
        $entry = $items[$index]
        $row = $entry.Row
        $name = [string](Get-WinToolNote -Object $row.Tweak -Name "name" -Default (Get-WinToolText "msg.tweak"))
        $result = $null
        if ($index -lt $results.Count) { $result = $results[$index] }
        if ($null -ne $result -and [bool]$result.Ok) {
            $state = [string]$result.State
            if ($state -eq "on" -or $state -eq "off") {
                Set-WinToolTweakToggleState -Row $row -State $state
            }
            else {
                $row.State = "unknown"
                $row.Checkbox.IsChecked = ([string]$entry.Direction -eq "Apply")
            }
            if ([string](Get-WinToolNote -Object $row.Tweak -Name "refresh" -Default "none") -eq "explorer") {
                $needsExplorer = $true
            }
            $verb = Get-WinToolText "msg.turned-on"
            if ([string]$entry.Direction -eq "Undo") { $verb = Get-WinToolText "msg.turned-off" }
            Write-WinToolLog -Message ("{0}: {1}." -f $verb, $name) -Level "ok"
        }
        else {
            $reason = $failure
            if ($null -ne $result) { $reason = [string]$result.Error }
            $row.Checkbox.IsChecked = [bool]$entry.Previous
            Write-WinToolLog -Message ((Get-WinToolText "msg.could-not-change-n-so-the-switch-went-back-n") -f $name, $reason) -Level "error"
        }
        $row.Checkbox.IsEnabled = $true
        Sync-WinToolTweakToggleTip -Row $row
    }
    if ($needsExplorer -and ((Get-WinToolUi -Name "TweakRestartExplorer").IsChecked -eq $true)) {
        Restart-WinToolExplorer
    }
    Sync-WinToolBusyState -Busy $false
    Sync-WinToolProgress -Value 100 -Text (Get-WinToolText "status.ready") -Indeterminate $false
    Update-WinToolTweakCount
    Sync-WinToolHomeTweakRow
}

function Complete-WinToolTweakQueueNow {
    param([object[]]$Item)
    $items = @($Item)
    $needsExplorer = $false
    try {
        # Tests can swap in their own runner and probe.
        $probe = $script:WinToolTweakProbeOverride
        if ($null -eq $probe) { $probe = Get-WinToolTweakProbe }
        $needsExplorer = Invoke-WinToolTweakItem -Item $items -Probe $probe -Runner $script:WinToolTweakRunnerOverride
        if ($needsExplorer -and ((Get-WinToolUi -Name "TweakRestartExplorer").IsChecked -eq $true)) {
            Restart-WinToolExplorer
        }
        Sync-WinToolProgress -Value 100 -Text (Get-WinToolText "status.ready") -Indeterminate $false
    }
    catch {
        Write-WinToolLog -Message ((Get-WinToolText "msg.tweaks-failed-n") -f $_.Exception.Message) -Level "error"
        Sync-WinToolProgress -Value 0 -Text (Get-WinToolText "status.ready") -Indeterminate $false
    }
    foreach ($entry in $items) {
        $entry.Row.Checkbox.IsEnabled = $true
        Sync-WinToolTweakToggleTip -Row $entry.Row
    }
    Update-WinToolTweakCount
    Sync-WinToolHomeTweakRow
}

function Get-WinToolCheckedTweak {
    # The tweaks that are on now; a saved profile keeps these.
    $selected = New-Object System.Collections.Generic.List[object]
    foreach ($row in @($script:WinToolState.TweakRows)) {
        if ($row.Checkbox.IsChecked -eq $true) {
            $selected.Add($row.Tweak)
        }
    }
    return $selected.ToArray()
}

function Request-WinToolTweakOn {
    # Turns on the given tweaks that are off, after one confirmation.
    param(
        [string[]]$Id,
        [Parameter(Mandatory = $true)][string]$Label,
        [switch]$NoConfirm
    )
    $wanted = @{}
    foreach ($item in @($Id)) {
        if (-not [string]::IsNullOrWhiteSpace($item)) { $wanted[$item] = $true }
    }
    $rows = @($script:WinToolState.TweakRows | Where-Object { $wanted.ContainsKey([string]$_.Id) -and $_.Checkbox.IsChecked -ne $true })
    if ($rows.Count -eq 0) {
        Write-WinToolLog -Message ((Get-WinToolText "msg.every-tweak-in-n-is-already-on") -f $Label) -Level "info"
        return
    }
    if ($script:WinToolState.Busy -or $null -ne $script:WinToolState.TweakQueue) {
        Write-WinToolLog -Message (Get-WinToolText "drivers.scan.wait") -Level "warn"
        return
    }
    $names = @($rows | Select-Object -First 10 | ForEach-Object { "- " + [string]$_.Tweak.name }) -join "`n"
    if ($rows.Count -gt 10) { $names += "`n- ..." }
    $ok = $true
    if (-not $NoConfirm) {
        $ok = Request-WinToolConfirmation -Message ((Get-WinToolText "msg.turn-on-n-tweak-s-from-n-n-wintool-creates-a-restore-poi") -f $rows.Count, $Label, $names) -Title (Get-WinToolText "ui.t.tweaks.Text")
    }
    if (-not $ok) {
        return
    }
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($row in $rows) {
        $row.Checkbox.IsChecked = $true
        $items.Add([pscustomobject]@{ Row = $row; Direction = "Apply"; Previous = $false })
    }
    Write-WinToolLog -Message ((Get-WinToolText "msg.turning-on-n-tweak-s-from-n") -f $rows.Count, $Label) -Level "info"
    # Home watches this flag to know the queue started.
    $script:WinToolState.TweakRequestStarted = $true
    Start-WinToolTweakQueue -Item $items.ToArray()
}

function Sync-WinToolTweakCheck {
    # Used when a profile is loaded: offers to turn its tweaks on.
    param(
        [string[]]$Id,
        [switch]$OnlyThese
    )
    $null = $OnlyThese
    if (@($Id).Count -eq 0) {
        return
    }
    Request-WinToolTweakOn -Id $Id -Label (Get-WinToolText "msg.the-profile")
}

function Select-WinToolPreset {
    param($Preset)
    $catalog = Get-WinToolTweakCatalog
    $ids = New-Object System.Collections.Generic.List[string]
    foreach ($tweak in @(Get-WinToolPresetTweak -Catalog $catalog -PresetId ([string]$Preset.id))) {
        $ids.Add([string]$tweak.id)
    }
    Request-WinToolTweakOn -Id $ids.ToArray() -Label (Get-WinToolText "msg.the-n-preset" $Preset.name)
}

function Update-WinToolTweakFilter {
    $query = [string](Get-WinToolUi -Name "TweakSearch").Text
    $any = $false
    foreach ($group in @($script:WinToolState.TweakGroups)) {
        $visible = 0
        foreach ($row in @($group.Rows)) {
            if (Test-WinToolTextMatch -Haystack $row.SearchText -Query $query) {
                $row.Panel.Visibility = "Visible"
                $visible++
                $any = $true
            }
            else {
                $row.Panel.Visibility = "Collapsed"
            }
        }
        if ($visible -eq 0) {
            $group.Card.Visibility = "Collapsed"
        }
        else {
            $group.Card.Visibility = "Visible"
        }
    }
    $width = [double]$script:WinToolState.TweakWidth
    if ($width -le 0) { $width = Get-WinToolTweakWidth }
    if ($width -le 0) { $width = 992 }
    Update-WinToolTweakLayout -Width $width
    $empty = Get-WinToolUi -Name "TweakEmpty"
    if ($any) {
        $empty.Visibility = "Collapsed"
    }
    else {
        $empty.Visibility = "Visible"
    }
}
