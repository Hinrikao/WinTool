# Copyright (c) 2026 Henrique
# SPDX-License-Identifier: MIT
#requires -Version 5.1

<#
.SYNOPSIS
    Run the non-UI parts of WinTool in the current PowerShell edition.
.DESCRIPTION
    Run this under both Windows PowerShell 5.1 and PowerShell 7. It checks
    that the restore point path, the Appx and DISM module loaders, background
    jobs, the helper pipe and the compiled types work, and that none of them
    leaves the session without its core cmdlets or WinTool functions.
#>
$ErrorActionPreference = "Stop"
if ($env:OS -ne "Windows_NT") {
    Write-Output "Skipping the compatibility test: it runs on Windows."
    exit 0
}

$script:WinToolRoot = Split-Path -Parent $PSScriptRoot
$script:WinToolEmbedded = $null
$script:WinToolApplyProfile = $null
$script:WinToolUnattended = $false
$script:WinToolShowConsole = $false
$script:WinToolEntryPath = Join-Path $script:WinToolRoot "wintool.ps1"
$script:WinToolVersion = ([System.IO.File]::ReadAllText((Join-Path $script:WinToolRoot "build/version.txt"))).Trim()
foreach ($relative in [System.IO.File]::ReadAllLines((Join-Path $script:WinToolRoot "build/files.txt"))) {
    $trimmed = $relative.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith("#")) { continue }
    . (Join-Path $script:WinToolRoot ($trimmed -replace '\\', '/'))
}
Initialize-WinToolLocale -Language en -Force | Out-Null

$edition = "{0} {1}" -f $PSVersionTable.PSEdition, $PSVersionTable.PSVersion
Write-Output ("Compatibility test on PowerShell " + $edition)
$failures = New-Object System.Collections.Generic.List[string]
$notFound = '(?i)not recognized|n.o . reconhecido|CommandNotFound|ObjectNotFound'

# Programs a job may call that a CI runner does not have.
$script:WinToolExternalCommand = @("winget", "winget.exe", "wsl", "wsl.exe", "oh-my-posh", "starship", "zoxide", "Delete-DeliveryOptimizationCache",
    # Installed by the script itself (Install-Module Microsoft.WinGet.Client).
    "Repair-WinGetPackageManager")

function Get-WinToolJobScriptSet {
    # Every script WinTool runs in a background runspace or the helper.
    $set = New-Object System.Collections.Generic.List[object]
    foreach ($name in @((Get-ChildItem Function: | Where-Object { $_.Name -match '^Get-WinTool\w*Script$' }).Name)) {
        $command = Get-Command -Name $name
        $mandatory = @($command.Parameters.Values | Where-Object { @($_.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0 })
        if ($mandatory.Count -gt 0) { continue }
        $text = & $name
        if ($text -is [string]) { $set.Add([pscustomobject]@{ Name = $name; Text = $text }) }
    }
    foreach ($id in @("junk", "clean", "tweaks", "startup", "drivers", "disk", "info", "sampler")) {
        $set.Add([pscustomobject]@{ Name = "Get-WinToolHomeCheckScript $id"; Text = (Get-WinToolHomeCheckScript -Id $id) })
    }
    foreach ($fix in @(Get-WinToolFixScriptName)) {
        $set.Add([pscustomobject]@{ Name = "Get-WinToolFixScript $fix"; Text = (Get-WinToolFixScript -Name $fix) })
    }
    return $set.ToArray()
}

function Test-WinToolJobScriptCommand {
    # Each command a job script calls must exist in that job: a function the
    # script defines, a WinTool function copied in by New-WinToolJobSessionState,
    # or a command in the default session state of this PowerShell edition.
    $problems = New-Object System.Collections.Generic.List[string]
    $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    $runspace = [runspacefactory]::CreateRunspace($state)
    $runspace.Open()
    try {
        foreach ($entry in @(Get-WinToolJobScriptSet)) {
            $closure = @(Get-WinToolFunctionClosure -ScriptText $entry.Text)
            $guarded = @([regex]::Matches($entry.Text, 'Get-Command\s+(?:-Name\s+)?["'']?([\w.-]+)') | ForEach-Object { $_.Groups[1].Value })
            foreach ($name in @(Get-WinToolScriptCommandName -ScriptText $entry.Text)) {
                if ($closure -contains $name -or $guarded -contains $name -or $script:WinToolExternalCommand -contains $name) { continue }
                if ($name -match '-WinTool') {
                    $problems.Add(("{0} calls {1}, which WinTool does not define." -f $entry.Name, $name))
                    continue
                }
                $probe = [powershell]::Create()
                $probe.Runspace = $runspace
                try {
                    $found = @($probe.AddCommand("Get-Command").AddParameter("Name", $name).AddParameter("ErrorAction", "SilentlyContinue").Invoke())
                }
                finally { $probe.Dispose() }
                if ($found.Count -eq 0) {
                    $problems.Add(("{0} calls {1}, which PowerShell {2} does not have." -f $entry.Name, $name, $PSVersionTable.PSVersion))
                }
            }
        }
    }
    finally { $runspace.Dispose() }
    return $problems.ToArray()
}

function Assert-WinToolSessionIntact {
    param([string]$After)
    foreach ($name in @("New-Object", "Get-Item", "New-ItemProperty", "ConvertTo-Json", "Get-CimInstance", "Stop-WinToolBackgroundWork", "Import-WinToolAppxModule", "Start-WinToolScriptJob")) {
        if ($null -eq (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
            $failures.Add(("{0}: {1} is no longer available." -f $After, $name))
        }
    }
    try { $null = New-Object System.Collections.Generic.List[string] }
    catch { $failures.Add(("{0}: New-Object failed: {1}" -f $After, $_.Exception.Message)) }
}

function Wait-WinToolTestJob {
    param($Job, [int]$Seconds = 120)
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    while (-not $Job.Sync.Done -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
    $done = [bool]$Job.Sync.Done
    try { $Job.PowerShell.Dispose() } catch { $null = $_.Exception.Message }
    try { $Job.Runspace.Dispose() } catch { $null = $_.Exception.Message }
    return $done
}

function Invoke-WinToolCompatStep {
    param([string]$Name, [scriptblock]$Body)
    $time = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        & $Body
        Write-Output ("[ok]   {0} ({1} ms)" -f $Name, $time.ElapsedMilliseconds)
    }
    catch {
        $failures.Add(("{0}: {1}" -f $Name, $_.Exception.Message))
        Write-Output ("[fail] {0}: {1}" -f $Name, $_.Exception.Message)
    }
    Assert-WinToolSessionIntact -After $Name
}

Invoke-WinToolCompatStep -Name "Compiled types" -Body {
    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    Initialize-WinToolCompiledType
    foreach ($type in @("WinToolThemeEntry", "WinTool.NativeMethods", "WinToolProcessPipe", "WinToolFontLoader")) {
        if ($null -eq ($type -as [type])) { throw "$type did not compile." }
    }
}

Invoke-WinToolCompatStep -Name "Helper pipe" -Body {
    $pipe = New-WinToolHelperServerPipe -Name ("WinTool.Compat." + [guid]::NewGuid().ToString("N"))
    $pipe.Dispose()
}

Invoke-WinToolCompatStep -Name "Appx module" -Body {
    Import-WinToolAppxModule
    $null = @(Get-AppxPackage -Name "Microsoft.DesktopAppInstaller" -ErrorAction SilentlyContinue)
}

Invoke-WinToolCompatStep -Name "DISM module" -Body {
    Import-WinToolDismModule
    if ($null -eq (Get-Command -Name Get-WindowsOptionalFeature -ErrorAction SilentlyContinue)) { throw "Get-WindowsOptionalFeature is missing." }
}

Invoke-WinToolCompatStep -Name "Restore point in this session" -Body {
    try { Invoke-WinToolRestorePoint -Description "WinTool compatibility test" }
    catch {
        # Windows Server runners may not support System Restore. A missing
        # command is still a bug.
        if ($_.Exception.Message -match $notFound) { throw }
        Write-Output ("       restore point refused by this machine: " + $_.Exception.Message)
    }
}

Invoke-WinToolCompatStep -Name "Restore point in a background job" -Body {
    $job = Start-WinToolScriptJob -ScriptText (Get-WinToolRestorePointScript) -Argument @("WinTool compatibility job")
    if (-not (Wait-WinToolTestJob -Job $job -Seconds 180)) { throw "The restore point job did not finish." }
    if (-not $job.Sync.Ok) {
        if ([string]$job.Sync.Error -match $notFound) { throw ([string]$job.Sync.Error) }
        Write-Output ("       restore point refused by this machine: " + [string]$job.Sync.Error)
    }
}

function Invoke-WinToolRestoreStub {
    # Runs the restore point script in its own runspace with stand-ins for
    # the WMI call and the Windows PowerShell 5.1 fallback; the registry
    # handling runs for real.
    param([string]$Invoke, [string]$Fallback, [string]$Interval)
    $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    # The script calls Get-WinToolText for its messages.
    $state.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry -ArgumentList "Get-WinToolText", 'param($Key) $rest = @($args); if ($rest.Count -gt 0) { return ($Key + " " + ($rest -join " ")) }; return $Key'))
    $runspace = [runspacefactory]::CreateRunspace($state)
    $runspace.Open()
    try {
        $calls = [System.Collections.Generic.List[string]]::new()
        $runspace.SessionStateProxy.SetVariable("WinToolCimCalls", $calls)
        $runspace.SessionStateProxy.SetVariable("WinToolRestoreInvoke", $Invoke)
        $runspace.SessionStateProxy.SetVariable("WinToolRestoreFallback", $Fallback)
        $runspace.SessionStateProxy.SetVariable("WinToolRestoreSessionInterval", $Interval)
        $sync = @{ Done = $false; Ok = $false; Error = $null }
        $powershell = [powershell]::Create()
        $powershell.Runspace = $runspace
        [void]$powershell.AddScript((Get-WinToolRestorePointScript)).AddArgument($sync).AddArgument("WinTool compatibility stub")
        $null = $powershell.Invoke()
        $powershell.Dispose()
        return [pscustomobject]@{ Sync = $sync; Calls = ($calls -join ","); Log = (@($sync.Log | ForEach-Object { [string]$_[1] }) -join " | ") }
    }
    finally { $runspace.Dispose() }
}

Invoke-WinToolCompatStep -Name "Restore point script with a stand-in for WMI" -Body {
    $ok = 'param($Method, $Argument) $global:WinToolCimCalls.Add("SystemRestore." + $Method); 0'
    $run = Invoke-WinToolRestoreStub -Invoke $ok -Fallback "" -Interval "0"
    if (-not $run.Sync.Done -or -not $run.Sync.Ok) { throw ("The restore point script failed: " + [string]$run.Sync.Error) }
    if ($run.Calls -ne "SystemRestore.Enable,SystemRestore.CreateRestorePoint") { throw ("Unexpected WMI calls: " + $run.Calls) }
    if ($run.Log -notmatch "elevated=" -or $run.Log -notmatch "Enable\('.:\\'\) returned 0" -or $run.Log -notmatch "created through WMI") { throw ("The attempts were not logged: " + $run.Log) }

    # Already on (RPSessionInterval=1): Enable is skipped.
    $run = Invoke-WinToolRestoreStub -Invoke $ok -Fallback "" -Interval "1"
    if (-not $run.Sync.Ok -or $run.Calls -ne "SystemRestore.CreateRestorePoint") { throw ("With protection on, the calls were: " + $run.Calls + " " + [string]$run.Sync.Error) }

    # Henrique's PC: WMI returns 5. The Windows PowerShell 5.1 fallback runs.
    $denied = 'param($Method, $Argument) $global:WinToolCimCalls.Add("SystemRestore." + $Method); 5'
    $fallbackOk = 'param($Command) $global:WinToolCimCalls.Add("powershell.exe"); if ($Command -notmatch "Enable-ComputerRestore" -or $Command -notmatch "Checkpoint-Computer" -or $Command -notmatch "MODIFY_SETTINGS") { throw "bad fallback command" }; [pscustomobject]@{ Output = "enable ok checkpoint ok"; ExitCode = 0 }'
    $run = Invoke-WinToolRestoreStub -Invoke $denied -Fallback $fallbackOk -Interval "0"
    if (-not $run.Sync.Ok -or $run.Calls -ne "SystemRestore.Enable,powershell.exe") { throw ("The 5.1 fallback did not rescue error 5: " + $run.Calls + " " + [string]$run.Sync.Error) }
    if ($run.Log -notmatch "returned 5" -or $run.Log -notmatch "Windows PowerShell 5.1 fallback") { throw ("The fallback was not logged: " + $run.Log) }

    # Both fail: the error names both and every attempt is logged.
    $fallbackBad = 'param($Command) [pscustomobject]@{ Output = "enable ok Checkpoint-Computer : access denied"; ExitCode = 1 }'
    $run = Invoke-WinToolRestoreStub -Invoke $denied -Fallback $fallbackBad -Interval "1"
    if ($run.Sync.Ok -or [string]$run.Sync.Error -notmatch "msg.windows-powershell-fallback-failed-n") { throw ("A double failure was reported as: " + [string]$run.Sync.Error) }
    if ($run.Log -notmatch "CreateRestorePoint returned 5" -or $run.Log -notmatch "exited 1" -or $run.Log -notmatch "not created") { throw ("The double failure was not logged: " + $run.Log) }
}

Invoke-WinToolCompatStep -Name "Restore point WMI connection enables privileges" -Body {
    # SystemRestore.Enable returns 5 (access denied) unless the connection
    # enables privileges, as Enable-ComputerRestore does in 5.1.
    Add-Type -AssemblyName System.Management
    $options = New-Object System.Management.ConnectionOptions
    $options.EnablePrivileges = $true
    $scope = New-Object System.Management.ManagementScope -ArgumentList "\\.\root\default", $options
    $scope.Connect()
    if (-not $scope.IsConnected) { throw "Could not connect to root\default with privileges enabled." }
    if ((Get-WinToolRestorePointScript) -notmatch 'EnablePrivileges = \$true') { throw "The restore point script does not enable privileges." }
}

Invoke-WinToolCompatStep -Name "Every background job script resolves its commands" -Body {
    $problems = @(Test-WinToolJobScriptCommand)
    if ($problems.Count -gt 0) { throw ($problems -join "; ") }
}

Invoke-WinToolCompatStep -Name "Tweak state job" -Body {
    $catalog = Get-WinToolTweakCatalog
    $tweaks = @(Get-WinToolNote -Object $catalog -Name "tweaks" -Default @())
    if ($tweaks.Count -eq 0) { throw "The tweak catalog is empty." }
    $script:WinToolState = @{ TweakRows = @($tweaks | ForEach-Object { [pscustomobject]@{ Id = [string]$_.id; Tweak = $_ } }) }
    $payload = Get-WinToolTweakStatePayload
    $job = Start-WinToolScriptJob -ScriptText (Get-WinToolTweakStateJobScript) -Argument @(, $payload)
    if (-not (Wait-WinToolTestJob -Job $job -Seconds 120)) { throw "The tweak state job did not finish." }
    if (-not $job.Sync.Ok) { throw ("The tweak state job failed: " + [string]$job.Sync.Error) }
    $read = @(([string]$job.Sync.Lines) -split "`n" | Where-Object { $_ -match "`t(on|off)$" })
    Write-Output ("       {0} of {1} tweaks have a known state." -f $read.Count, $tweaks.Count)
    if ($read.Count -eq 0) { throw "The tweak state job read no tweak." }
}

Invoke-WinToolCompatStep -Name "Home tweaks check job" -Body {
    $recommended = @(Get-WinToolPresetTweak -Catalog (Get-WinToolTweakCatalog) -PresetId "recommended")
    $job = Start-WinToolHomeJob -ScriptText (Get-WinToolHomeCheckScript -Id "tweaks") -Argument @(, $recommended) -WithWinTool
    if (-not (Wait-WinToolTestJob -Job $job -Seconds 120)) { throw "The Home tweaks job did not finish." }
    if (-not $job.Sync.Ok) { throw ("The Home tweaks job failed: " + [string]$job.Sync.Error) }
}

Invoke-WinToolCompatStep -Name "Helper send script runs in its own runspace" -Body {
    # The helper jobs build their send script inside the job runspace. Run it
    # against an in-memory pipe pair so it never touches this session.
    $name = "WinTool.Compat." + [guid]::NewGuid().ToString("N")
    $server = New-WinToolHelperServerPipe -Name $name
    $client = New-WinToolHelperClientPipe -Name $name
    try {
        $connect = $server.WaitForConnectionAsync()
        $client.Connect(5000)
        $connect.GetAwaiter().GetResult()
        $serverReader = [System.IO.StreamReader]::new($server)
        $serverWriter = [System.IO.StreamWriter]::new($server)
        $serverWriter.AutoFlush = $true
        $peer = [pscustomobject]@{
            Pipe = $client
            Reader = [System.IO.StreamReader]::new($client)
            Writer = [System.IO.StreamWriter]::new($client)
            Gate = [System.Threading.SemaphoreSlim]::new(1, 1)
        }
        $sync = [hashtable]::Synchronized(@{ Done = $false; Ok = $false; Error = $null })
        $runspace = New-WinToolHelperJobRunspace
        $powershell = [powershell]::Create()
        $powershell.Runspace = $runspace
        [void]$powershell.AddScript('param($Send, $Sync, $Client) try { $r = & ([scriptblock]::Create([string]$Send)) $Client "ping" $null 20; $Sync.Ok = [bool]$r.Ok; $Sync.Error = [string]$r.Result } catch { $Sync.Error = $_.Exception.Message } finally { $Sync.Done = $true }')
        [void]$powershell.AddArgument((Get-WinToolHelperIsolatedSendScript)).AddArgument($sync).AddArgument($peer)
        $handle = $powershell.BeginInvoke()
        $request = Read-WinToolHelperLine -Reader $serverReader
        $null = Invoke-WinToolHelperHostCommand -Message $request -Writer $serverWriter
        if (-not $handle.AsyncWaitHandle.WaitOne(20000)) { throw "The send script did not return." }
        $powershell.Dispose()
        $runspace.Dispose()
        if (-not $sync.Ok -or $sync.Error -ne "pong") { throw ("The send script failed: " + [string]$sync.Error) }
    }
    finally {
        $client.Dispose()
        $server.Dispose()
    }
}

Invoke-WinToolCompatStep -Name "Tweak changes run in a background job" -Body {
    $key = "HKCU:\Software\WinToolCompatTest"
    $tweak = [pscustomobject]@{
        id = "compat-test"; name = "Compatibility test"; refresh = "none"
        apply = [pscustomobject]@{ type = "registry"; entries = @([pscustomobject]@{ path = $key; name = "Value"; value = 1; kind = "DWord" }) }
        undo = [pscustomobject]@{ type = "registry"; entries = @([pscustomobject]@{ path = $key; name = "Value"; value = 0; kind = "DWord" }) }
    }
    try {
        foreach ($direction in @("Apply", "Undo")) {
            $work = @(@{ Tweak = $tweak; Direction = $direction; Helper = $false })
            $job = Start-WinToolScriptJob -ScriptText (Get-WinToolTweakApplyScript) -Argument @($work, (Get-WinToolHelperIsolatedSendScript), $null)
            $sync = $job.Sync
            if (-not (Wait-WinToolTestJob -Job $job -Seconds 60)) { throw "The tweak job did not finish." }
            $result = @($sync.Results)[0]
            if (-not $sync.Ok -or $null -eq $result -or -not [bool]$result.Ok) { throw ("The tweak job failed: " + [string]$sync.Error + " " + [string]$result.Error) }
            $expected = "on"
            if ($direction -eq "Undo") { $expected = "off" }
            if ([string]$result.State -ne $expected) { throw ("After {0} the tweak read {1}, not {2}." -f $direction, $result.State, $expected) }
            $logged = 0
            $entry = $null
            while ($sync.Log.TryDequeue([ref]$entry)) { $logged++ }
            if ($logged -eq 0) { throw "The tweak job sent no log lines back." }
        }
    }
    finally {
        Remove-Item -LiteralPath $key -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-WinToolCompatStep -Name "Save dialogs accept every translated filter and the report saves while the log is written" -Body {
    # pt-BR "Salvar relatorio" failed: its filter had no "|" parts and the
    # SaveFileDialog threw ArgumentException before it opened.
    Add-Type -AssemblyName PresentationFramework
    # Every filter WinTool passes to a dialog, built in both cultures.
    $filterParts = @(, @("filter.textFile", "*.txt", "filter.allFiles", "*.*"), @("filter.profile", "*.json"), @("filter.winget", "*.json"))
    try {
        foreach ($lang in @("en", "pt-BR")) {
            Initialize-WinToolLocale -Language $lang -Force | Out-Null
            foreach ($part in $filterParts) {
                $save = New-Object Microsoft.Win32.SaveFileDialog
                $save.Filter = New-WinToolDialogFilter -Part $part
                $open = New-Object Microsoft.Win32.OpenFileDialog
                $open.Filter = New-WinToolDialogFilter -Part $part
            }
        }
        Initialize-WinToolLocale -Language "pt-BR" -Force | Out-Null
        $script:WinToolState = @{}
        Initialize-WinToolActivityState
        Start-WinToolActivity -Title (Get-WinToolText "button.scanDrivers") | Out-Null
        Add-WinToolActivityStep -Status "ok" -Message (Get-WinToolText "drivers.scan.listed" 3) | Out-Null
        Complete-WinToolActivity -Summary "ok" -Status "ok" | Out-Null
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("wintool-compat-save-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $target = Join-Path $dir "wintool-activity.txt"
        $logPath = Join-Path $dir "wintool.log"
        $logger = [powershell]::Create()
        $null = $logger.AddScript({ param($path) for ($i = 0; $i -lt 2000; $i++) { try { [IO.File]::AppendAllText($path, ("linha " + $i + [Environment]::NewLine)) } catch { $null = $_ } } }).AddArgument($logPath)
        $async = $logger.BeginInvoke()
        try {
            $script:WinToolUiSavePath = $target
            for ($i = 0; $i -lt 20; $i++) {
                Write-WinToolDiagnosticLine -Line ("compat " + $i) -Path $logPath
                Save-WinToolActivityReport
            }
        }
        finally {
            $script:WinToolUiSavePath = $null
            $null = $logger.EndInvoke($async)
            $logger.Dispose()
        }
        $saved = [IO.File]::ReadAllText($target)
        if (-not $saved.Contains((Get-WinToolText "button.scanDrivers"))) { throw "The pt-BR activity report was not written." }
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    finally {
        Initialize-WinToolLocale -Language en -Force | Out-Null
    }
}

if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Output ("FAILED: " + $failure) }
    throw ("{0} compatibility check(s) failed on PowerShell {1}." -f $failures.Count, $edition)
}
Write-Output ("All compatibility checks passed on PowerShell " + $edition + ".")
