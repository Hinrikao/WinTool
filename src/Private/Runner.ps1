# Copyright (c) 2026 Henrique
# SPDX-License-Identifier: MIT

function Get-WinToolModuleScript {
    param(
        [string]$Name = "Terminal-Icons"
    )
    if ($Name -notmatch '^[A-Za-z0-9.-]+$') {
        throw (Get-WinToolText "msg.unexpected-module-name-n" $Name)
    }
    # PowerShellGet 1.0 (Windows PowerShell 5.1) lacks some switches, so they
    # are only passed when this Install-Module has them.
    $scriptText = @'
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$nuget = Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue
if ($null -eq $nuget) {
    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
}
$gallery = Get-PSRepository -Name PSGallery -ErrorAction SilentlyContinue
if ($null -eq $gallery) {
    Register-PSRepository -Default
}
Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
$options = @{ Name = "__MODULE__"; Scope = "CurrentUser"; Force = $true }
$installer = Get-Command -Name Install-Module
if ($installer.Parameters.ContainsKey("AllowClobber")) { $options["AllowClobber"] = $true }
if ($installer.Parameters.ContainsKey("SkipPublisherCheck")) { $options["SkipPublisherCheck"] = $true }
Install-Module @options
$installed = Get-Module -ListAvailable -Name "__MODULE__" | Sort-Object Version -Descending | Select-Object -First 1
Write-Output ("__MODULE__ " + [string]$installed.Version + " installed.")
'@
    return $scriptText.Replace("__MODULE__", $Name)
}

function Get-WinToolWingetStepAction {
    param($Step)
    $action = [string](Get-WinToolNote -Object $Step -Name "Action" -Default "install")
    if ([string]::IsNullOrWhiteSpace($action)) {
        $action = "install"
    }
    return $action
}

function Test-WinToolStepSuccess {
    param(
        [Parameter(Mandatory = $true)]$Step,
        [int]$ExitCode
    )
    $codes = @(Get-WinToolNote -Object $Step -Name "SuccessCodes" -Default @(0))
    foreach ($code in $codes) {
        if ([int]$code -eq $ExitCode) {
            return $true
        }
    }
    return $false
}

function Get-WinToolPlanCommand {
    param(
        [Parameter(Mandatory = $true)]$Step
    )
    $type = [string]$Step.Type
    if (Test-WinToolLocalStepType -Type $type) {
        return $null
    }
    if ($type -eq "winget") {
        return [pscustomobject]@{
            FilePath = Get-WinToolWingetPath
            ArgumentList = @(Get-WinToolWingetArgument -Id ([string]$Step.WingetId) -Scope ([string]$Step.Scope) -Action (Get-WinToolWingetStepAction -Step $Step))
        }
    }
    if ($type -eq "process") {
        return [pscustomobject]@{
            FilePath = [string]$Step.FilePath
            ArgumentList = @($Step.Arguments)
        }
    }
    if ($type -eq "module") {
        $moduleName = [string](Get-WinToolNote -Object $Step -Name "Module" -Default "Terminal-Icons")
        $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) ("WinTool-module-" + $moduleName + ".ps1")
        Write-WinToolUtf8File -Path $scriptPath -Text (Get-WinToolModuleScript -Name $moduleName)
        $hostPath = $null
        if ([string]$Step.Host -eq "pwsh") {
            Sync-WinToolProcessPath
            $command = Get-Command -Name "pwsh.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $command) {
                $hostPath = [string]$command.Source
            }
            else {
                foreach ($candidate in @(
                        ([string]$env:ProgramFiles + "\PowerShell\7\pwsh.exe"),
                        ([string]$env:LOCALAPPDATA + "\Programs\PowerShell\7\pwsh.exe"),
                        ([string]$env:LOCALAPPDATA + "\Microsoft\WindowsApps\pwsh.exe")
                    )) {
                    if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate)) {
                        $hostPath = $candidate
                        break
                    }
                }
            }
        }
        else {
            $hostPath = Join-Path $env:SystemRoot "System32/WindowsPowerShell/v1.0/powershell.exe"
        }
        return [pscustomobject]@{
            FilePath = $hostPath
            ArgumentList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath)
        }
    }
    if ($type -eq "fix-script") {
        $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) ("WinTool-fix-" + [string]$Step.Script + ".ps1")
        Write-WinToolUtf8File -Path $scriptPath -Text (Get-WinToolFixScript -Name ([string]$Step.Script))
        return [pscustomobject]@{
            FilePath = (Get-WinToolSystemFile -RelativePath "System32\WindowsPowerShell\v1.0\powershell.exe")
            ArgumentList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath)
        }
    }
    if ($type -eq "inline-script") {
        $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) ("WinTool-" + [string]$Step.Name + ".ps1")
        Write-WinToolUtf8File -Path $scriptPath -Text ([string]$Step.Text)
        return [pscustomobject]@{
            FilePath = (Get-WinToolSystemFile -RelativePath "System32\WindowsPowerShell\v1.0\powershell.exe")
            ArgumentList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath)
        }
    }
    if ($type -eq "wsl-install") {
        $distro = Get-WinToolWslDistroName -Step $Step
        $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) "WinTool-wsl-install.ps1"
        Write-WinToolUtf8File -Path $scriptPath -Text (Get-WinToolWslInstallScript -Distro $distro)
        return [pscustomobject]@{
            FilePath = (Get-WinToolSystemFile -RelativePath "System32\WindowsPowerShell\v1.0\powershell.exe")
            ArgumentList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath)
        }
    }
    if ($type -eq "font-download") {
        $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) "WinTool-font-download.ps1"
        $body = Get-WinToolFontDownloadScript -Step $Step
        Write-WinToolUtf8File -Path $scriptPath -Text $body
        $hostPath = Join-Path $env:SystemRoot "System32/WindowsPowerShell/v1.0/powershell.exe"
        return [pscustomobject]@{
            FilePath = $hostPath
            ArgumentList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath)
        }
    }
    if ($type -eq "tool-download") {
        $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) "WinTool-tool-download.ps1"
        $body = Get-WinToolToolDownloadScript -Url ([string]$Step.Url) -FileName ([string]$Step.FileName)
        Write-WinToolUtf8File -Path $scriptPath -Text $body
        $hostPath = Join-Path $env:SystemRoot "System32/WindowsPowerShell/v1.0/powershell.exe"
        return [pscustomobject]@{
            FilePath = $hostPath
            ArgumentList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath)
        }
    }
    if ($type -eq "wsl-shell") {
        $distro = Get-WinToolWslDistroName -Step $Step
        $bashPath = Join-Path ([System.IO.Path]::GetTempPath()) "WinTool-wsl-setup.sh"
        Write-WinToolUtf8File -Path $bashPath -Text (Get-WinToolWslSetupText -Step $Step)
        $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) "WinTool-wsl-shell.ps1"
        Write-WinToolUtf8File -Path $scriptPath -Text (Get-WinToolWslShellScript -Distro $distro -ScriptPath $bashPath)
        return [pscustomobject]@{
            FilePath = (Get-WinToolSystemFile -RelativePath "System32\WindowsPowerShell\v1.0\powershell.exe")
            ArgumentList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath)
        }
    }
    throw (Get-WinToolText "msg.unknown-plan-step-n" $type)
}

# Steps that run inside WinTool instead of as a separate program. Both the
# window's runner and Invoke-WinToolPlan ask Get-WinToolPlanCommand first; a
# $null answer means "run it here", so every type listed here needs a handler.
$script:WinToolLocalStepHandlers = [ordered]@{
    "font" = "Invoke-WinToolFontStep"
    "ligatures" = "Invoke-WinToolLigatureStep"
    "profile" = "Invoke-WinToolProfileStep"
    "scheme" = "Invoke-WinToolSchemeStep"
    "starship-preset" = "Invoke-WinToolStarshipPresetStep"
    "wsl-profile" = "Invoke-WinToolWslProfileStep"
    "banner" = "Invoke-WinToolTerminalBannerStep"
}

function Test-WinToolLocalStepType {
    param(
        [string]$Type
    )
    return $script:WinToolLocalStepHandlers.Contains([string]$Type)
}

function Invoke-WinToolFontStep {
    param($Step)
    $size = 12
    if ($null -ne $Step.PSObject.Properties["Size"] -and [int]$Step.Size -gt 0) { $size = [int]$Step.Size }
    Invoke-WinToolTerminalFont -Face ([string]$Step.Face) -Match ([string]$Step.Match) -Size $size
}

function Invoke-WinToolLigatureStep {
    param($Step)
    $null = $Step
    Invoke-WinToolTerminalLigature
}

function Invoke-WinToolProfileStep {
    param($Step)
    $refresh = [bool](Get-WinToolNote -Object $Step -Name "RefreshTheme" -Default $false)
    if ($refresh) {
        return [bool](Write-WinToolShellProfile -PromptId ([string]$Step.Prompt) -TerminalIcons ([bool]$Step.TerminalIcons) -PromptStyle ([string]$Step.PromptStyle) -PsReadLine ([bool]$Step.PsReadLine) -Zoxide ([bool]$Step.Zoxide) -RefreshTheme)
    }
    return [bool](Write-WinToolShellProfile -PromptId ([string]$Step.Prompt) -TerminalIcons ([bool]$Step.TerminalIcons) -PromptStyle ([string]$Step.PromptStyle) -PsReadLine ([bool]$Step.PsReadLine) -Zoxide ([bool]$Step.Zoxide))
}

function Invoke-WinToolSchemeStep {
    param($Step)
    Invoke-WinToolTerminalScheme -SchemeId ([string]$Step.SchemeId)
}

function Invoke-WinToolStarshipPresetStep {
    param($Step)
    Invoke-WinToolStarshipPreset -Preset ([string]$Step.Preset)
}

function Invoke-WinToolWslProfileStep {
    param($Step)
    Invoke-WinToolWslTerminalProfile -Distro (Get-WinToolWslDistroName -Step $Step) -Face ([string]$Step.Face) -Match ([string]$Step.Match)
}

function Invoke-WinToolLocalStep {
    param(
        [Parameter(Mandatory = $true)]$Step
    )
    $type = [string]$Step.Type
    if (-not (Test-WinToolLocalStepType -Type $type)) {
        throw (Get-WinToolText "msg.step-n-is-not-a-local-step" $type)
    }
    return (& ([string]$script:WinToolLocalStepHandlers[$type]) -Step $Step)
}

function Invoke-WinToolPlan {
    param(
        $Step,
        $Cache,
        [switch]$Update
    )
    $steps = @($Step)
    $index = 0
    $skipZsh = $false
    if ($null -eq $Cache) {
        $Cache = Get-WinToolPackageCache
    }
    $tally = New-WinToolPlanTally
    foreach ($item in $steps) {
        $index++
        if ([string]$item.Type -eq "wsl-shell" -and $skipZsh) {
            Write-WinToolLog -Message (Get-WinToolText "msg.zsh-setup-is-waiting-on-a-reboot-run-terminal-setup-agai") -Level "warn"
            continue
        }
        $decision = Set-WinToolPlanStepDecision -Step $item -Cache $Cache -Update:$Update
        if (-not [bool]$decision.Run) {
            Write-WinToolLog -Message ((Get-WinToolText "msg.n-n-n-already-installed-skipped") -f $index, $steps.Count, (Get-WinToolStepLabel -Step $item)) -Level "ok"
            Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome ([string]$decision.Outcome)
            continue
        }
        Write-WinToolLog -Message ("[{0}/{1}] {2}" -f $index, $steps.Count, (Get-WinToolStepLabel -Step $item)) -Level "info"
        $command = Get-WinToolPlanCommand -Step $item
        if ($null -eq $command) {
            try {
                $changed = Invoke-WinToolLocalStep -Step $item
                if ([string]$decision.Outcome -eq "config") {
                    if ($changed -eq $false) {
                        Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome "config-unchanged"
                    }
                    else {
                        Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome "config-changed"
                    }
                }
                else {
                    Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome ([string]$decision.Outcome)
                }
            }
            catch {
                Write-WinToolLog -Message ((Get-WinToolText "msg.n-failed-n") -f (Get-WinToolStepLabel -Step $item), $_.Exception.Message) -Level "error"
                Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome "failed"
            }
            continue
        }
        if ([string]::IsNullOrWhiteSpace([string]$command.FilePath) -or -not (Test-Path -LiteralPath ([string]$command.FilePath))) {
            Write-WinToolLog -Message ((Get-WinToolText "msg.skipped-n-because-the-program-was-not-found") -f (Get-WinToolStepLabel -Step $item)) -Level "warn"
            continue
        }
        $result = Invoke-WinToolCapturedProcess -FilePath ([string]$command.FilePath) -ArgumentList @($command.ArgumentList)
        if (-not [string]::IsNullOrWhiteSpace($result.Output)) {
            foreach ($line in ($result.Output -split '\r?\n')) {
                if (-not [string]::IsNullOrWhiteSpace($line)) {
                    Write-WinToolLog -Message $line.Trim() -Level "info"
                }
            }
        }
        if ([string]$item.Type -eq "winget") {
            $outcome = ConvertTo-WinToolWingetResult -ExitCode $result.ExitCode -Output $result.Output
            if ($outcome.Status -eq "Failed") {
                Write-WinToolLog -Message ((Get-WinToolText "msg.n-failed-exit-n") -f (Get-WinToolStepLabel -Step $item), $result.ExitCode) -Level "error"
                Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome "failed"
            }
            elseif ($outcome.Status -eq "AlreadyInstalled") {
                Write-WinToolLog -Message ("{0}: {1}." -f (Get-WinToolStepLabel -Step $item), (Get-WinToolWingetOutcomeText -Action (Get-WinToolWingetStepAction -Step $item) -Status $outcome.Status)) -Level "ok"
                Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome "already-had"
            }
            else {
                Write-WinToolLog -Message ((Get-WinToolText "msg.n-done") -f (Get-WinToolStepLabel -Step $item)) -Level "ok"
                $bucket = [string]$decision.Outcome
                if ([string]::IsNullOrWhiteSpace($bucket)) { $bucket = "install" }
                Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome $bucket
            }
        }
        elseif (-not (Test-WinToolStepSuccess -Step $item -ExitCode $result.ExitCode)) {
            Write-WinToolLog -Message ((Get-WinToolText "msg.n-exited-with-code-n") -f (Get-WinToolStepLabel -Step $item), $result.ExitCode) -Level "error"
            Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome "failed"
        }
        else {
            Write-WinToolLog -Message ((Get-WinToolText "msg.n-done") -f (Get-WinToolStepLabel -Step $item)) -Level "ok"
            $bucket = [string]$decision.Outcome
            if ([string]::IsNullOrWhiteSpace($bucket)) { $bucket = "install" }
            Add-WinToolPlanStepOutcome -Tally $tally -Step $item -Outcome $bucket
        }
        if ([string]$item.Type -eq "wsl-install" -and $result.Output -match "(?i)reboot") {
            $skipZsh = $true
            Write-WinToolLog -Message (Get-WinToolText "msg.windows-asked-for-a-reboot-before-wsl-can-finish") -Level "warn"
        }
    }
    $summary = Format-WinToolPlanSummary -Tally $tally
    if (-not [string]::IsNullOrWhiteSpace($summary) -and $summary -ne "Nothing to do.") {
        Write-WinToolLog -Message $summary -Level "ok"
    }
}

$script:WinToolCommandNameCache = @{}
$script:WinToolClosureCache = @{}

function Get-WinToolAstCommandName {
    # The command names an AST calls, minus the functions it defines itself.
    param([Parameter(Mandatory = $true)]$Ast)
    $defined = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($definition in $Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        [void]$defined.Add([string]$definition.Name)
    }
    $names = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($command in $Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $name = $command.GetCommandName()
        if (-not [string]::IsNullOrWhiteSpace($name) -and -not $defined.Contains($name)) {
            [void]$names.Add($name)
        }
    }
    return @($names)
}

function Get-WinToolScriptCommandName {
    param([AllowEmptyString()][string]$ScriptText)
    if ([string]::IsNullOrEmpty($ScriptText)) { return @() }
    if (-not $script:WinToolCommandNameCache.ContainsKey($ScriptText)) {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($ScriptText, [ref]$tokens, [ref]$errors)
        $script:WinToolCommandNameCache[$ScriptText] = @(Get-WinToolAstCommandName -Ast $ast)
    }
    return @($script:WinToolCommandNameCache[$ScriptText])
}

function Get-WinToolFunctionClosure {
    # Every WinTool function the given script or functions reach, so a job
    # runspace never meets a WinTool command that is not defined there.
    param(
        [AllowEmptyString()][string]$ScriptText,
        [string[]]$FunctionName = @()
    )
    $key = ([string]$ScriptText) + [char]0 + (@($FunctionName) -join ",")
    if ($script:WinToolClosureCache.ContainsKey($key)) {
        return @($script:WinToolClosureCache[$key])
    }
    $found = New-Object 'System.Collections.Generic.List[string]'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    # A name match, not a parse: walking ASTs costs ~5 ms per function on the
    # UI thread. A WinTool name in a comment only copies one extra function.
    $pattern = [regex]'[A-Za-z]+-WinTool[A-Za-z0-9]+'
    foreach ($name in @($FunctionName)) {
        if (-not [string]::IsNullOrWhiteSpace($name)) { $queue.Enqueue([string]$name) }
    }
    foreach ($match in $pattern.Matches([string]$ScriptText)) { $queue.Enqueue($match.Value) }
    while ($queue.Count -gt 0) {
        $name = $queue.Dequeue()
        if (-not $seen.Add($name)) { continue }
        $command = $ExecutionContext.InvokeCommand.GetCommand($name, [System.Management.Automation.CommandTypes]::Function)
        if ($null -eq $command) { continue }
        $found.Add([string]$command.Name)
        foreach ($match in $pattern.Matches([string]$command.Definition)) {
            if (-not $seen.Contains($match.Value)) { $queue.Enqueue($match.Value) }
        }
    }
    $result = @($found.ToArray())
    $script:WinToolClosureCache[$key] = $result
    return $result
}

function New-WinToolJobSessionState {
    # The default session state (every built-in cmdlet), plus the WinTool
    # functions the job script reaches.
    param(
        [AllowEmptyString()][string]$ScriptText,
        [string[]]$FunctionName = @()
    )
    $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    $names = @(Get-WinToolFunctionClosure -ScriptText $ScriptText -FunctionName $FunctionName)
    foreach ($name in $names) {
        $command = $ExecutionContext.InvokeCommand.GetCommand($name, [System.Management.Automation.CommandTypes]::Function)
        $state.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name, [string]$command.Definition))
    }
    if ($names -contains "Get-WinToolText") {
        # The job reads the loaded text tables; it must not load locales again.
        foreach ($entry in @(
                @("WinToolText", $script:WinToolText),
                @("WinToolEnglishText", $script:WinToolEnglishText),
                @("WinToolLanguage", $script:WinToolLanguage),
                @("WinToolLocaleReady", ($null -ne $script:WinToolText)))) {
            $state.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new($entry[0], $entry[1], ""))
        }
    }
    return $state
}

function Start-WinToolScriptJob {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptText,
        [object[]]$Argument,
        [string[]]$FunctionName = @()
    )
    $sync = [hashtable]::Synchronized(@{
        Done = $false
        Ok = $false
        Error = $null
    })
    $state = New-WinToolJobSessionState -ScriptText $ScriptText -FunctionName $FunctionName
    $runspace = [runspacefactory]::CreateRunspace($state)
    $runspace.ApartmentState = "STA"
    $runspace.Open()
    $powershell = [powershell]::Create()
    $powershell.Runspace = $runspace
    [void]$powershell.AddScript($ScriptText)
    [void]$powershell.AddArgument($sync)
    foreach ($item in @($Argument)) {
        [void]$powershell.AddArgument($item)
    }
    [void]$powershell.BeginInvoke()
    return [pscustomobject]@{
        PowerShell = $powershell
        Handle = $null
        Sync = $sync
        Runspace = $runspace
    }
}
