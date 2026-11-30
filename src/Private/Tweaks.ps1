# Copyright (c) 2026 Henrique
# SPDX-License-Identifier: MIT

function Get-WinToolTweakStep {
    param(
        [Parameter(Mandatory = $true)]$Tweak,
        [Parameter(Mandatory = $true)][ValidateSet("Apply", "Undo")][string]$Direction
    )
    $block = $null
    if ($Direction -eq "Apply") {
        $block = Get-WinToolNote -Object $Tweak -Name "apply"
    }
    else {
        $block = Get-WinToolNote -Object $Tweak -Name "undo"
    }
    $steps = New-Object System.Collections.Generic.List[object]
    if ($null -eq $block) {
        return $steps.ToArray()
    }
    Add-WinToolActionStep -Action $block -Tweak $Tweak -Steps $steps
    return $steps.ToArray()
}

function Add-WinToolActionStep {
    param(
        $Action,
        $Tweak,
        $Steps
    )
    $type = [string](Get-WinToolNote -Object $Action -Name "type" -Default "")
    if ($type -eq "group") {
        foreach ($child in @(Get-WinToolNote -Object $Action -Name "actions" -Default @())) {
            Add-WinToolActionStep -Action $child -Tweak $Tweak -Steps $Steps
        }
        return
    }
    if ($type -eq "registry") {
        foreach ($entry in @(Get-WinToolNote -Object $Action -Name "entries" -Default @())) {
            $Steps.Add([pscustomobject]@{
                Type = "registry-set"
                Path = [string](Get-WinToolNote -Object $entry -Name "path" -Default "")
                Name = [string](Get-WinToolNote -Object $entry -Name "name" -Default "")
                Value = Get-WinToolNote -Object $entry -Name "value"
                Kind = [string](Get-WinToolNote -Object $entry -Name "kind" -Default "DWord")
            })
        }
        return
    }
    if ($type -eq "registry-remove") {
        foreach ($entry in @(Get-WinToolNote -Object $Action -Name "entries" -Default @())) {
            $Steps.Add([pscustomobject]@{
                Type = "registry-remove-value"
                Path = [string](Get-WinToolNote -Object $entry -Name "path" -Default "")
                Name = [string](Get-WinToolNote -Object $entry -Name "name" -Default "")
            })
        }
        return
    }
    if ($type -eq "registry-key") {
        $Steps.Add([pscustomobject]@{
            Type = "registry-key"
            Operation = [string](Get-WinToolNote -Object $Action -Name "operation" -Default "")
            Path = [string](Get-WinToolNote -Object $Action -Name "path" -Default "")
            DefaultValue = Get-WinToolNote -Object $Action -Name "defaultValue" -Default $null
        })
        return
    }
    if ($type -eq "service") {
        $Steps.Add([pscustomobject]@{
            Type = "service"
            Name = [string](Get-WinToolNote -Object $Action -Name "name" -Default "")
            StartupType = [string](Get-WinToolNote -Object $Action -Name "startupType" -Default "Manual")
            Stop = [bool](Get-WinToolNote -Object $Action -Name "stop" -Default $false)
        })
        return
    }
    if ($type -eq "scheduled-task") {
        $Steps.Add([pscustomobject]@{
            Type = "scheduled-task"
            TaskName = [string](Get-WinToolNote -Object $Action -Name "taskName" -Default "")
            TaskPath = [string](Get-WinToolNote -Object $Action -Name "taskPath" -Default "")
            State = [string](Get-WinToolNote -Object $Action -Name "state" -Default "Enabled")
        })
        return
    }
    if ($type -eq "appx") {
        $packages = New-Object System.Collections.Generic.List[string]
        foreach ($package in @(Get-WinToolNote -Object $Action -Name "packages" -Default @())) {
            $packages.Add([string]$package)
        }
        $Steps.Add([pscustomobject]@{
            Type = "appx-remove"
            Packages = $packages.ToArray()
        })
        return
    }
    if ($type -eq "appx-restore") {
        $apply = Get-WinToolNote -Object $Tweak -Name "apply"
        $packages = New-Object System.Collections.Generic.List[string]
        foreach ($package in @(Get-WinToolNote -Object $apply -Name "packages" -Default @())) {
            $packages.Add([string]$package)
        }
        $Steps.Add([pscustomobject]@{
            Type = "appx-restore"
            Packages = $packages.ToArray()
        })
        return
    }
    throw (Get-WinToolText "msg.wintool-does-not-know-how-to-run-the-tweak-action-n" $type)
}

function Get-WinToolRestorePointScript {
    $scriptText = @'
param($Sync, $Description)
$ErrorActionPreference = "Stop"
# Every attempt goes to $Sync.Log; the caller writes it to wintool.log.
if ($null -eq $Sync.Log) { $Sync.Log = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)) }
$log = {
    param([string]$Level, [string]$Text)
    [void]$Sync.Log.Add(@($Level, ("Restore point: " + $Text)))
}
$key = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore"
$hadFrequency = $false
$previousFrequency = 0
$frequencySet = $false
try {
    $drive = $env:SystemDrive + "\"
    $elevated = $false
    try { $elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { $elevated = $false }
    & $log "info" ("PowerShell {0} {1}, elevated={2}, process {3}, drive {4}" -f $PSVersionTable.PSEdition, $PSVersionTable.PSVersion, $elevated, $PID, $drive)

    # WMI call. Tests swap it through WinToolRestoreInvoke. Arguments go in by
    # name from GetMethodParameters: Enable takes Drive and WaitTillEnabled,
    # and the old positional call left WaitTillEnabled out.
    $invoke = $null
    if (-not [string]::IsNullOrWhiteSpace([string]$global:WinToolRestoreInvoke)) {
        $invoke = [scriptblock]::Create([string]$global:WinToolRestoreInvoke)
    }
    else {
        $invoke = {
            param([string]$Method, [hashtable]$Argument)
            try { Add-Type -AssemblyName System.Management -ErrorAction Stop } catch { $null = $_ }
            $options = New-Object System.Management.ConnectionOptions
            $options.EnablePrivileges = $true
            $options.Impersonation = [System.Management.ImpersonationLevel]::Impersonate
            $options.Authentication = [System.Management.AuthenticationLevel]::PacketPrivacy
            $scope = New-Object System.Management.ManagementScope -ArgumentList "\\localhost\root\default", $options
            $scope.Connect()
            $class = New-Object System.Management.ManagementClass -ArgumentList $scope, (New-Object System.Management.ManagementPath -ArgumentList "SystemRestore"), $null
            try {
                $in = $class.GetMethodParameters($Method)
                foreach ($name in @($Argument.Keys)) { $in[$name] = $Argument[$name] }
                $out = $class.InvokeMethod($Method, $in, $null)
                return [int]$out["ReturnValue"]
            }
            finally {
                # On a machine without the class, Dispose itself throws "Not found".
                try { $class.Dispose() } catch { $null = $_ }
            }
        }
    }

    # RPSessionInterval=1 means protection is already on for the system
    # drive; Enable is then skipped (it returned 5 on a PC where it was on).
    $interval = $null
    if (-not [string]::IsNullOrWhiteSpace([string]$global:WinToolRestoreSessionInterval)) { $interval = [int]$global:WinToolRestoreSessionInterval }
    else {
        try { $interval = [int](Get-ItemProperty -LiteralPath $key -Name "RPSessionInterval" -ErrorAction Stop).RPSessionInterval } catch { $interval = $null }
    }
    $policy = "HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\SystemRestore"
    if (Test-Path -LiteralPath $policy) {
        $values = Get-ItemProperty -LiteralPath $policy -ErrorAction SilentlyContinue
        if ($null -ne $values -and ([int]$values.DisableSR -eq 1 -or [int]$values.DisableConfig -eq 1)) {
            & $log "error" "turned off by policy (DisableSR or DisableConfig)"
            throw (Get-WinToolText "msg.system-restore-is-turned-off-by-a-policy")
        }
    }

    if (Test-Path -LiteralPath $key) {
        $item = Get-ItemProperty -LiteralPath $key -Name "SystemRestorePointCreationFrequency" -ErrorAction SilentlyContinue
        if ($null -ne $item) {
            $hadFrequency = $true
            $previousFrequency = [int]$item.SystemRestorePointCreationFrequency
        }
    }
    else {
        New-Item -Path $key -Force | Out-Null
    }
    # Windows skips a second restore point within 24 hours unless this is 0.
    New-ItemProperty -LiteralPath $key -Name "SystemRestorePointCreationFrequency" -PropertyType DWord -Value 0 -Force | Out-Null
    $frequencySet = $true
    & $log "info" "SystemRestorePointCreationFrequency set to 0 for this restore point"

    $failure = $null
    if ($interval -eq 1) {
        & $log "info" "System Restore is already on (RPSessionInterval=1); Enable skipped"
    }
    else {
        try {
            $code = [int](& $invoke "Enable" @{ Drive = $drive; WaitTillEnabled = $true })
            & $log "info" ("WMI SystemRestore.Enable('{0}') returned {1}" -f $drive, $code)
            if ($code -ne 0 -and $code -ne 1056) { $failure = (Get-WinToolText "msg.system-restore-could-not-be-turned-on-n-n") -f $drive, $code }
        }
        catch {
            & $log "warn" ("WMI SystemRestore.Enable failed: " + $_.Exception.Message)
            $failure = $_.Exception.Message
        }
    }
    if ($null -eq $failure) {
        try {
            # Type 12 is MODIFY_SETTINGS, event 100 is BEGIN_SYSTEM_CHANGE.
            $created = [int](& $invoke "CreateRestorePoint" @{ Description = [string]$Description; RestorePointType = [uint32]12; EventType = [uint32]100 })
            & $log "info" ("WMI SystemRestore.CreateRestorePoint returned {0}" -f $created)
            if ($created -ne 0) { $failure = (Get-WinToolText "msg.windows-did-not-create-the-restore-point-n") -f $created }
        }
        catch {
            & $log "warn" ("WMI SystemRestore.CreateRestorePoint failed: " + $_.Exception.Message)
            $failure = $_.Exception.Message
        }
    }

    if ($null -ne $failure) {
        # Fallback: Windows PowerShell 5.1's own cmdlets in a child process.
        & $log "warn" ("WMI path failed (" + $failure + "); trying Windows PowerShell 5.1 Enable-ComputerRestore and Checkpoint-Computer")
        $safe = ([string]$Description).Replace("'", "''")
        $command = "`$ErrorActionPreference = 'Stop'; `$ProgressPreference = 'SilentlyContinue'; " +
            "try { Enable-ComputerRestore -Drive '" + $drive + "'; 'enable ok' } catch { 'enable: ' + `$_.Exception.Message }; " +
            "Checkpoint-Computer -Description '" + $safe + "' -RestorePointType MODIFY_SETTINGS -WarningVariable cw -WarningAction SilentlyContinue; " +
            "if (`$cw.Count -gt 0) { throw [string]`$cw[0] }; 'checkpoint ok'"
        $output = ""
        $exitCode = -1
        if (-not [string]::IsNullOrWhiteSpace([string]$global:WinToolRestoreFallback)) {
            $result = & ([scriptblock]::Create([string]$global:WinToolRestoreFallback)) $command
            $output = [string]$result.Output
            $exitCode = [int]$result.ExitCode
        }
        else {
            $exe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
            $output = (& $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded 2>&1 | Out-String)
            $exitCode = [int]$LASTEXITCODE
        }
        $clean = (($output -replace "\s+", " ").Trim())
        & $log "info" ("powershell.exe exited {0}: {1}" -f $exitCode, $clean)
        if ($exitCode -ne 0 -or $clean -notmatch "checkpoint ok") {
            & $log "error" "Windows PowerShell 5.1 fallback failed too"
            throw ($failure + " " + (Get-WinToolText "msg.windows-powershell-fallback-failed-n" $clean))
        }
        & $log "ok" "created by the Windows PowerShell 5.1 fallback"
    }
    else {
        & $log "ok" "created through WMI"
    }
    $Sync.Ok = $true
}
catch {
    $Sync.Ok = $false
    $Sync.Error = $_.Exception.Message
    & $log "error" ("not created: " + $_.Exception.Message)
}
finally {
    if ($frequencySet) {
        try {
            if ($hadFrequency) { New-ItemProperty -LiteralPath $key -Name "SystemRestorePointCreationFrequency" -PropertyType DWord -Value $previousFrequency -Force | Out-Null }
            else { Remove-ItemProperty -LiteralPath $key -Name "SystemRestorePointCreationFrequency" -ErrorAction SilentlyContinue }
        }
        catch { & $log "warn" ("could not restore SystemRestorePointCreationFrequency: " + $_.Exception.Message) }
    }
}
$Sync.Done = $true
'@
    return $scriptText
}

function Write-WinToolRestorePointLog {
    # Writes the attempts a restore point job recorded to wintool.log.
    param($Sync)
    if ($null -eq $Sync -or $null -eq $Sync.Log) { return }
    foreach ($entry in @($Sync.Log.ToArray())) {
        $level = [string]$entry[0]
        if ($level -notin @("info", "ok", "warn", "error")) { $level = "info" }
        if ($null -ne $script:WinToolHelperLogCallback) {
            # In the elevated helper this forwards the line to the window,
            # which writes wintool.log.
            Write-WinToolLog -Message ([string]$entry[1]) -Level $level
            continue
        }
        # Technical detail for bug reports: wintool.log only. The log panel
        # gets the translated result line from the caller.
        $prefix = "INFO"
        if ($level -eq "ok") { $prefix = " OK " }
        elseif ($level -eq "warn") { $prefix = "WARN" }
        elseif ($level -eq "error") { $prefix = "FAIL" }
        Write-WinToolDiagnosticLine -Line ("{0}  {1}  {2}" -f (Get-Date -Format "HH:mm:ss"), $prefix, [string]$entry[1])
    }
    $Sync.Log.Clear()
}

function Invoke-WinToolRestorePoint {
    param(
        [string]$Description = (Get-WinToolText "msg.wintool-before-tweaks")
    )
    if (-not (Test-WinToolWindows)) {
        throw (Get-WinToolText "msg.restore-points-can-only-be-created-on-windows")
    }
    $sync = @{
        Done = $false
        Ok = $false
        Error = $null
    }
    $body = [scriptblock]::Create((Get-WinToolRestorePointScript))
    & $body $sync $Description
    # In the elevated helper Write-WinToolLog forwards these to the window.
    Write-WinToolRestorePointLog -Sync $sync
    if (-not $sync.Ok) {
        $reason = [string]$sync.Error
        if ([string]::IsNullOrWhiteSpace($reason)) {
            $reason = Get-WinToolText "msg.no-details-were-returned"
        }
        throw (Get-WinToolText "msg.restore-point-was-not-created-n" $reason)
    }
}

function Start-WinToolRestorePointJob {
    param(
        [string]$Description = (Get-WinToolText "msg.wintool-before-tweaks")
    )
    if (-not (Test-WinToolAdministrator)) {
        return (Start-WinToolHelperRestorePointJob -Description $Description)
    }
    return (Start-WinToolScriptJob -ScriptText (Get-WinToolRestorePointScript) -Argument @($Description))
}

function Stop-WinToolThread {
    param($Job)
    if ($null -eq $Job) {
        return
    }
    # Module cleanup can wait on a compatibility session even after the worker
    # has published its final result. The window no longer needs that runspace.
    if ($Job.Sync.Done -and $null -ne $script:WinToolWindow -and ("WinToolProcessPipe" -as [type])) {
        [WinToolProcessPipe]::DisposeCompletedJob($Job.PowerShell, $Job.Runspace)
        return
    }
    try { $Job.PowerShell.Stop() } catch { $null = $_.Exception.Message }
    try { $Job.PowerShell.Dispose() } catch { $null = $_.Exception.Message }
    try { $Job.Runspace.Close() } catch { $null = $_.Exception.Message }
    try { $Job.Runspace.Dispose() } catch { $null = $_.Exception.Message }
}

function Initialize-WinToolNativeMethod {
    return (Add-WinToolCSharpType -Name "WinTool.NativeMethods" -ReferenceType @([object]) -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace WinTool {
    public static class NativeMethods {
        [DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = true)]
        public static extern IntPtr SendMessageTimeout(
            IntPtr hWnd, int Msg, IntPtr wParam, string lParam,
            int fuFlags, int uTimeout, out IntPtr lpdwResult);
    }
}
"@)
}

function Send-WinToolSettingChange {
    if (-not (Test-WinToolWindows)) {
        return
    }
    $null = Initialize-WinToolNativeMethod
    if (-not ("WinTool.NativeMethods" -as [type])) {
        return
    }
    $result = [IntPtr]::Zero
    [WinTool.NativeMethods]::SendMessageTimeout([IntPtr]0xffff, 0x001A, [IntPtr]::Zero, "ImmersiveColorSet", 2, 200, [ref]$result) | Out-Null
    [WinTool.NativeMethods]::SendMessageTimeout([IntPtr]0xffff, 0x001A, [IntPtr]::Zero, "Policy", 2, 200, [ref]$result) | Out-Null
}

function Restart-WinToolExplorer {
    if (-not (Test-WinToolWindows)) {
        return
    }
    Write-WinToolLog -Message (Get-WinToolText "msg.restarting-file-explorer-so-the-changes-show-up") -Level "info"
    Stop-Process -Name "explorer" -Force -ErrorAction SilentlyContinue
}

function Invoke-WinToolTweakStep {
    param(
        [Parameter(Mandatory = $true)]$Step
    )
    if (-not (Test-WinToolWindows)) {
        throw (Get-WinToolText "msg.tweaks-can-only-be-applied-on-windows")
    }
    $type = [string]$Step.Type
    if ($type -eq "registry-set") {
        if (-not (Test-Path -LiteralPath $Step.Path)) {
            New-Item -Path $Step.Path -Force | Out-Null
        }
        if ([string]::IsNullOrEmpty([string]$Step.Name)) {
            Set-Item -LiteralPath $Step.Path -Value $Step.Value
            return
        }
        New-ItemProperty -LiteralPath $Step.Path -Name $Step.Name -Value $Step.Value -PropertyType $Step.Kind -Force | Out-Null
        return
    }
    if ($type -eq "registry-remove-value") {
        if (Test-Path -LiteralPath $Step.Path) {
            Remove-ItemProperty -LiteralPath $Step.Path -Name $Step.Name -ErrorAction SilentlyContinue
        }
        return
    }
    if ($type -eq "registry-key") {
        if ($Step.Operation -eq "remove") {
            if (Test-Path -LiteralPath $Step.Path) {
                Remove-Item -LiteralPath $Step.Path -Recurse -Force
            }
            return
        }
        if (-not (Test-Path -LiteralPath $Step.Path)) {
            New-Item -Path $Step.Path -Force | Out-Null
        }
        if ($null -ne $Step.DefaultValue) {
            Set-Item -LiteralPath $Step.Path -Value ([string]$Step.DefaultValue)
        }
        return
    }
    if ($type -eq "service") {
        $service = Get-Service -Name $Step.Name -ErrorAction SilentlyContinue
        if ($null -eq $service) {
            Write-WinToolLog -Message (Get-WinToolText "msg.service-n-is-not-on-this-pc-skipped" $($Step.Name)) -Level "warn"
            return
        }
        Set-Service -Name $Step.Name -StartupType $Step.StartupType
        if ($Step.Stop -and $Step.StartupType -eq "Disabled") {
            Stop-Service -Name $Step.Name -Force -ErrorAction SilentlyContinue
        }
        return
    }
    if ($type -eq "scheduled-task") {
        $task = Get-ScheduledTask -TaskName $Step.TaskName -TaskPath $Step.TaskPath -ErrorAction SilentlyContinue
        if ($null -eq $task) {
            Write-WinToolLog -Message (Get-WinToolText "msg.scheduled-task-n-was-not-found-skipped" $($Step.TaskName)) -Level "warn"
            return
        }
        if ($Step.State -eq "Disabled") {
            Disable-ScheduledTask -TaskName $Step.TaskName -TaskPath $Step.TaskPath | Out-Null
        }
        else {
            Enable-ScheduledTask -TaskName $Step.TaskName -TaskPath $Step.TaskPath | Out-Null
        }
        return
    }
    if ($type -eq "appx-remove") {
        foreach ($name in @($Step.Packages)) {
            Import-WinToolAppxModule
            $packages = @(Get-AppxPackage -Name $name -ErrorAction SilentlyContinue)
            if ($packages.Count -eq 0) {
                Write-WinToolLog -Message (Get-WinToolText "msg.n-is-not-installed-for-this-user-skipped" $name) -Level "info"
                continue
            }
            foreach ($package in $packages) {
                Remove-AppxPackage -Package $package.PackageFullName
                Write-WinToolLog -Message (Get-WinToolText "msg.removed-n" $($package.Name)) -Level "ok"
            }
        }
        return
    }
    if ($type -eq "appx-restore") {
        $provisioned = @(Get-AppxProvisionedPackage -Online)
        foreach ($name in @($Step.Packages)) {
            $match = $null
            foreach ($package in $provisioned) {
                if ([string]$package.DisplayName -eq $name) {
                    $match = $package
                    break
                }
            }
            if ($null -eq $match) {
                Write-WinToolLog -Message (Get-WinToolText "msg.cannot-restore-n-because-windows-no-longer-has-a-provisi" $name) -Level "warn"
                continue
            }
            $manifest = Join-Path ([string]$match.InstallLocation) "AppxManifest.xml"
            if (-not (Test-Path -LiteralPath $manifest)) {
                Write-WinToolLog -Message (Get-WinToolText "msg.cannot-restore-n-because-its-manifest-is-missing" $name) -Level "warn"
                continue
            }
            Add-AppxPackage -Register -DisableDevelopmentMode $manifest
            Write-WinToolLog -Message (Get-WinToolText "msg.restored-n" $name) -Level "ok"
        }
        return
    }
    throw (Get-WinToolText "msg.unknown-tweak-step-n" $type)
}

function Invoke-WinToolTweakChange {
    param(
        $Tweak,
        [Parameter(Mandatory = $true)][ValidateSet("Apply", "Undo")][string]$Direction,
        [bool]$RestartExplorer = $false
    )
    $needsExplorer = $false
    $needsTheme = $false
    foreach ($item in @($Tweak)) {
        $name = [string](Get-WinToolNote -Object $item -Name "name" -Default "Tweak")
        Write-WinToolLog -Message ("{0}: {1}" -f $Direction, $name) -Level "info"
        $steps = @(Get-WinToolTweakStep -Tweak $item -Direction $Direction)
        foreach ($step in $steps) {
            Invoke-WinToolTweakStep -Step $step
        }
        $refresh = [string](Get-WinToolNote -Object $item -Name "refresh" -Default "none")
        if ($refresh -eq "explorer") {
            $needsExplorer = $true
        }
        if ($refresh -eq "theme") {
            $needsTheme = $true
        }
    }
    if ($needsTheme) {
        Send-WinToolSettingChange
    }
    if ($needsExplorer -and $RestartExplorer) {
        Restart-WinToolExplorer
    }
}

# Reading the current state of a tweak. A probe is a hashtable of script
# blocks that read Windows; tests pass a fake one.
function Get-WinToolTweakProbe {
    $script:WinToolAppxNames = $null
    return @{
        ReadValue = {
            param($Path, $Name)
            if (-not (Test-Path -LiteralPath $Path)) {
                return $null
            }
            $key = Get-Item -LiteralPath $Path -ErrorAction Stop
            return $key.GetValue([string]$Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        }
        KeyExists = {
            param($Path)
            return (Test-Path -LiteralPath $Path)
        }
        ServiceStart = {
            param($Name)
            $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
            if ($null -eq $service) {
                return $null
            }
            return [string]$service.StartType
        }
        TaskState = {
            param($TaskPath, $TaskName)
            $task = Get-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue
            if ($null -eq $task) {
                return $null
            }
            return [string]$task.State
        }
        AppxInstalled = {
            param($Name)
            if ($null -eq $script:WinToolAppxNames) {
                $names = @{}
                Import-WinToolAppxModule
                foreach ($package in @(Get-AppxPackage -ErrorAction Stop)) {
                    $names[[string]$package.Name] = $true
                }
                $script:WinToolAppxNames = $names
            }
            return $script:WinToolAppxNames.ContainsKey([string]$Name)
        }
    }
}

function Test-WinToolTweakStepState {
    # Returns "on", "off" or "unknown" for one apply step.
    param(
        [Parameter(Mandatory = $true)]$Step,
        [Parameter(Mandatory = $true)][hashtable]$Probe
    )
    try {
        switch ([string]$Step.Type) {
            "registry-set" {
                $current = & $Probe.ReadValue ([string]$Step.Path) ([string]$Step.Name)
                if ($null -eq $current) {
                    return "off"
                }
                $kind = [string]$Step.Kind
                if ($kind -eq "DWord" -or $kind -eq "QWord") {
                    $wantedNumber = [int64]0
                    $currentNumber = [int64]0
                    if (-not [int64]::TryParse([string]$Step.Value, [ref]$wantedNumber)) { return "unknown" }
                    if ($current -is [int] -or $current -is [long] -or $current -is [uint32] -or $current -is [uint64]) {
                        $currentNumber = [int64]$current
                    }
                    elseif (-not [int64]::TryParse([string]$current, [ref]$currentNumber)) {
                        return "off"
                    }
                    # DWORDs above 0x7FFFFFFF come back negative from the registry.
                    if ($kind -eq "DWord" -and $currentNumber -lt 0) { $currentNumber += 4294967296 }
                    if ($kind -eq "DWord" -and $wantedNumber -lt 0) { $wantedNumber += 4294967296 }
                    if ($currentNumber -eq $wantedNumber) { return "on" }
                    return "off"
                }
                if ($kind -eq "String" -or $kind -eq "ExpandString" -or [string]::IsNullOrEmpty($kind)) {
                    if ([string]$current -eq [string]$Step.Value) { return "on" }
                    return "off"
                }
                return "unknown"
            }
            "registry-remove-value" {
                $current = & $Probe.ReadValue ([string]$Step.Path) ([string]$Step.Name)
                if ($null -eq $current) { return "on" }
                return "off"
            }
            "registry-key" {
                $exists = [bool](& $Probe.KeyExists ([string]$Step.Path))
                if ([string]$Step.Operation -eq "remove") {
                    if ($exists) { return "off" }
                    return "on"
                }
                if ($exists) { return "on" }
                return "off"
            }
            "service" {
                $start = & $Probe.ServiceStart ([string]$Step.Name)
                if ($null -eq $start) { return "unknown" }
                if ([string]$start -eq [string]$Step.StartupType) { return "on" }
                return "off"
            }
            "scheduled-task" {
                $state = & $Probe.TaskState ([string]$Step.TaskPath) ([string]$Step.TaskName)
                if ($null -eq $state) { return "unknown" }
                $disabled = ([string]$state -eq "Disabled")
                if (([string]$Step.State -eq "Disabled") -eq $disabled) { return "on" }
                return "off"
            }
            "appx-remove" {
                foreach ($name in @($Step.Packages)) {
                    if ([bool](& $Probe.AppxInstalled ([string]$name))) { return "off" }
                }
                return "on"
            }
            default {
                return "unknown"
            }
        }
    }
    catch {
        return "unknown"
    }
}

function Get-WinToolTweakState {
    # "on" when every apply step is already in place, "off" when one is not,
    # "unknown" when the state cannot be read.
    param(
        [Parameter(Mandatory = $true)]$Tweak,
        [Parameter(Mandatory = $true)][hashtable]$Probe
    )
    $steps = @()
    try {
        $steps = @(Get-WinToolTweakStep -Tweak $Tweak -Direction "Apply")
    }
    catch {
        return "unknown"
    }
    if ($steps.Count -eq 0) {
        return "unknown"
    }
    $unknown = $false
    foreach ($step in $steps) {
        $state = Test-WinToolTweakStepState -Step $step -Probe $Probe
        if ($state -eq "off") {
            return "off"
        }
        if ($state -eq "unknown") {
            $unknown = $true
        }
    }
    if ($unknown) {
        return "unknown"
    }
    return "on"
}

function Get-WinToolTweakStateJobScript {
    # Same answers as Test-WinToolTweakStepState, with no UI functions in scope.
    $scriptText = @'
param($Sync, $Items)
$ErrorActionPreference = "Continue"
try {
    $script:WinToolJobAppx = $null
    function Read-WinToolJobValue {
        param($Path, $Name)
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        $key = Get-Item -LiteralPath $Path -ErrorAction Stop
        return $key.GetValue([string]$Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    }
    function Test-WinToolJobStep {
        param($Step)
        try {
            switch ([string]$Step.Type) {
                "registry-set" {
                    $current = Read-WinToolJobValue ([string]$Step.Path) ([string]$Step.Name)
                    if ($null -eq $current) { return "off" }
                    $kind = [string]$Step.Kind
                    if ($kind -eq "DWord" -or $kind -eq "QWord") {
                        $wantedNumber = [int64]0
                        $currentNumber = [int64]0
                        if (-not [int64]::TryParse([string]$Step.Value, [ref]$wantedNumber)) { return "unknown" }
                        if ($current -is [int] -or $current -is [long] -or $current -is [uint32] -or $current -is [uint64]) {
                            $currentNumber = [int64]$current
                        }
                        elseif (-not [int64]::TryParse([string]$current, [ref]$currentNumber)) {
                            return "off"
                        }
                        if ($kind -eq "DWord" -and $currentNumber -lt 0) { $currentNumber += 4294967296 }
                        if ($kind -eq "DWord" -and $wantedNumber -lt 0) { $wantedNumber += 4294967296 }
                        if ($currentNumber -eq $wantedNumber) { return "on" }
                        return "off"
                    }
                    if ($kind -eq "String" -or $kind -eq "ExpandString" -or [string]::IsNullOrEmpty($kind)) {
                        if ([string]$current -eq [string]$Step.Value) { return "on" }
                        return "off"
                    }
                    return "unknown"
                }
                "registry-remove-value" {
                    $current = Read-WinToolJobValue ([string]$Step.Path) ([string]$Step.Name)
                    if ($null -eq $current) { return "on" }
                    return "off"
                }
                "registry-key" {
                    $exists = Test-Path -LiteralPath ([string]$Step.Path)
                    if ([string]$Step.Operation -eq "remove") {
                        if ($exists) { return "off" }
                        return "on"
                    }
                    if ($exists) { return "on" }
                    return "off"
                }
                "service" {
                    $service = Get-Service -Name ([string]$Step.Name) -ErrorAction SilentlyContinue
                    if ($null -eq $service) { return "unknown" }
                    if ([string]$service.StartType -eq [string]$Step.StartupType) { return "on" }
                    return "off"
                }
                "scheduled-task" {
                    $task = Get-ScheduledTask -TaskName ([string]$Step.TaskName) -TaskPath ([string]$Step.TaskPath) -ErrorAction SilentlyContinue
                    if ($null -eq $task) { return "unknown" }
                    $disabled = ([string]$task.State -eq "Disabled")
                    if (([string]$Step.State -eq "Disabled") -eq $disabled) { return "on" }
                    return "off"
                }
                "appx-remove" {
                    if ($null -eq $script:WinToolJobAppx) {
                        $script:WinToolJobAppx = @{}
                        Import-WinToolAppxModule
                        foreach ($package in @(Get-AppxPackage -ErrorAction Stop)) {
                            $script:WinToolJobAppx[[string]$package.Name] = $true
                        }
                    }
                    foreach ($name in @($Step.Packages)) {
                        if ($script:WinToolJobAppx.ContainsKey([string]$name)) { return "off" }
                    }
                    return "on"
                }
                default { return "unknown" }
            }
        }
        catch {
            return "unknown"
        }
    }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($Items)) {
        $id = [string]$item.Id
        $steps = @($item.Steps)
        $state = "on"
        if ($steps.Count -eq 0) { $state = "unknown" }
        else {
            $unknown = $false
            foreach ($step in $steps) {
                $one = Test-WinToolJobStep -Step $step
                if ($one -eq "off") { $state = "off"; $unknown = $false; break }
                if ($one -eq "unknown") { $unknown = $true }
            }
            if ($state -ne "off" -and $unknown) { $state = "unknown" }
        }
        $lines.Add($id + "`t" + $state)
    }
    $Sync.Lines = ($lines.ToArray() -join "`n")
    $Sync.Ok = $true
}
catch {
    $Sync.Ok = $false
    $Sync.Error = $_.Exception.Message
}
finally {
    $Sync.Done = $true
}
'@
    return $scriptText
}

function Set-WinToolTweakToggleState {
    # Puts a row's switch in line with a detected state. Unknown shows off.
    param(
        [Parameter(Mandatory = $true)]$Row,
        [Parameter(Mandatory = $true)][string]$State
    )
    $Row.State = $State
    $Row.Checkbox.IsChecked = ($State -eq "on")
}

function Invoke-WinToolTweakItem {
    # Runs the queued switch changes. Each item is @{ Row; Direction; Previous }.
    # A change that throws puts the switch back where it was. Returns $true
    # when File Explorer should be restarted.
    param(
        [object[]]$Item,
        [Parameter(Mandatory = $true)][hashtable]$Probe,
        [scriptblock]$Runner
    )
    if ($null -eq $Runner) {
        $Runner = {
            param($Tweak, $Direction)
            if (-not (Test-WinToolAdministrator) -and (Test-WinToolTweakNeedsAdmin -Tweak $Tweak)) {
                $result = Invoke-WinToolHelperTweakChange -TweakId ([string]$Tweak.id) -Direction $Direction
                if (-not [bool]$result.Ok) {
                    $message = [string]$result.Message
                    if ([string]::IsNullOrWhiteSpace($message)) {
                        $message = Get-WinToolText "error.helperFailed"
                    }
                    throw $message
                }
                return
            }
            Invoke-WinToolTweakChange -Tweak $Tweak -Direction $Direction -RestartExplorer $false
        }
    }
    $needsExplorer = $false
    foreach ($entry in @($Item)) {
        $row = $entry.Row
        $name = [string](Get-WinToolNote -Object $row.Tweak -Name "name" -Default "Tweak")
        try {
            & $Runner $row.Tweak ([string]$entry.Direction)
            $state = Get-WinToolTweakState -Tweak $row.Tweak -Probe $Probe
            if ($state -eq "unknown") {
                $row.State = "unknown"
                $row.Checkbox.IsChecked = ([string]$entry.Direction -eq "Apply")
            }
            else {
                Set-WinToolTweakToggleState -Row $row -State $state
            }
            if ([string](Get-WinToolNote -Object $row.Tweak -Name "refresh" -Default "none") -eq "explorer") {
                $needsExplorer = $true
            }
            $verb = Get-WinToolText "msg.turned-on"
            if ([string]$entry.Direction -eq "Undo") { $verb = Get-WinToolText "msg.turned-off" }
            Write-WinToolLog -Message ("{0}: {1}." -f $verb, $name) -Level "ok"
        }
        catch {
            $row.Checkbox.IsChecked = [bool]$entry.Previous
            Write-WinToolLog -Message ((Get-WinToolText "msg.could-not-change-n-so-the-switch-went-back-n") -f $name, $_.Exception.Message) -Level "error"
        }
        $row.Checkbox.IsEnabled = $true
    }
    return $needsExplorer
}
