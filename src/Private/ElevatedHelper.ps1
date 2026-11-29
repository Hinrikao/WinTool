# Copyright (c) 2026 Henrique
# SPDX-License-Identifier: MIT

# A hidden elevated helper talks to the (possibly non-admin) WinTool window
# over a named pipe. The GUI starts it on the first action that needs
# administrator approval, keeps it for the session, and stops it on close.
# A non-admin process cannot elevate itself in place; this helper is the new
# process Windows creates at UAC, kept out of sight.

$script:WinToolHelperClient = $null
$script:WinToolHelperProcess = $null
$script:WinToolHelperPipeName = $null
$script:WinToolHelperLogCallback = $null

function Test-WinToolElevateAtStart {
    return ($env:WINTOOL_ELEVATE_AT_START -eq "1")
}

function Test-WinToolShouldDetachHost {
    param(
        [bool]$ShowConsole,
        [bool]$Unattended,
        [string]$HiddenChild
    )
    if ($ShowConsole -or $Unattended) {
        return $false
    }
    if ($HiddenChild -eq "1") {
        return $false
    }
    return $true
}

function Test-WinToolCurrentShouldDetachHost {
    return (Test-WinToolShouldDetachHost -ShowConsole (Test-WinToolShowConsole) -Unattended ([bool]$script:WinToolUnattended) -HiddenChild ([string]$env:WINTOOL_HIDDEN))
}

function Get-WinToolSameUserSddl {
    if (-not (Test-WinToolWindows)) {
        return $null
    }
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    # Full control for this user, medium mandatory label so a normal and an
    # elevated copy of the same account can both open the object.
    return ("D:(A;;GA;;;{0})S:(ML;;NW;;;ME)" -f $sid)
}

function Get-WinToolHelperAllowedFactory {
    return @(
        "Get-WinToolRestorePointScript",
        "Get-WinToolDriverBackupScript",
        "Get-WinToolDriverOfflineScript",
        "Get-WinToolDriverAudioScript",
        "Get-WinToolDriverNetworkScript",
        "Get-WinToolDriverRemoveScript",
        "Get-WinToolDriverRescanScript",
        "Get-WinToolDriverToggleScript",
        "Get-WinToolUpdateInstallScript",
        "Get-WinToolDriverRollbackScript"
    )
}

function Test-WinToolHelperFactoryAllowed {
    param([string]$Name)
    return ((Get-WinToolHelperAllowedFactory) -contains [string]$Name)
}

function Test-WinToolTweakStepNeedsAdmin {
    param($Step)
    if ($null -eq $Step) {
        return $false
    }
    $type = [string](Get-WinToolNote -Object $Step -Name "type" -Default "")
    if ($type -in @("service", "scheduled-task", "appx")) {
        return $true
    }
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @(Get-WinToolNote -Object $Step -Name "entries" -Default @())) {
        $paths.Add([string](Get-WinToolNote -Object $entry -Name "path" -Default ""))
    }
    $paths.Add([string](Get-WinToolNote -Object $Step -Name "path" -Default ""))
    foreach ($path in $paths) {
        if ($path -match '^(HKLM|HKEY_LOCAL_MACHINE|HKCR|HKEY_CLASSES_ROOT):') {
            return $true
        }
    }
    return $false
}

function Test-WinToolTweakNeedsAdmin {
    param($Tweak)
    if ($null -eq $Tweak) {
        return $false
    }
    foreach ($name in @("apply", "undo")) {
        if (Test-WinToolTweakStepNeedsAdmin -Step (Get-WinToolNote -Object $Tweak -Name $name)) {
            return $true
        }
    }
    return $false
}

function Test-WinToolPlanNeedsAdmin {
    param($Step)
    foreach ($item in @($Step)) {
        if ($null -eq $item) { continue }
        $type = [string](Get-WinToolNote -Object $item -Name "Type" -Default (Get-WinToolNote -Object $item -Name "type" -Default ""))
        if ($type -in @("fix-script", "wsl-install")) {
            return $true
        }
        $file = [string](Get-WinToolNote -Object $item -Name "FilePath" -Default (Get-WinToolNote -Object $item -Name "file" -Default ""))
        if ($file -match '(?i)(Dism|sfc|netsh|pnputil|bcdedit)\.exe$') {
            return $true
        }
        $scope = [string](Get-WinToolNote -Object $item -Name "Scope" -Default "")
        if ($type -eq "winget" -and $scope -match '(?i)machine|allusers') {
            return $true
        }
    }
    return $false
}

function Get-WinToolHelperPipeName {
    if (-not [string]::IsNullOrWhiteSpace($script:WinToolHelperPipeName)) {
        return $script:WinToolHelperPipeName
    }
    if (-not [string]::IsNullOrWhiteSpace($env:WINTOOL_HELPER_PIPE)) {
        return [string]$env:WINTOOL_HELPER_PIPE
    }
    return $null
}

function New-WinToolHelperPipeSecurity {
    if (-not (Test-WinToolWindows)) {
        return $null
    }
    $security = New-Object System.IO.Pipes.PipeSecurity
    $sddl = Get-WinToolSameUserSddl
    if (-not [string]::IsNullOrWhiteSpace($sddl)) {
        try {
            $security.SetSecurityDescriptorSddlForm($sddl)
            return $security
        }
        catch {
            $null = $_.Exception.Message
        }
    }
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $rule = New-Object System.IO.Pipes.PipeAccessRule($sid, [System.IO.Pipes.PipeAccessRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)
    $security.AddAccessRule($rule)
    return $security
}

function New-WinToolHelperServerPipe {
    param(
        [Parameter(Mandatory = $true)][string]$Name
    )
    $security = New-WinToolHelperPipeSecurity
    if ($PSVersionTable.PSEdition -eq "Core") {
        return [System.IO.Pipes.NamedPipeServerStreamAcl]::Create(
            $Name, [System.IO.Pipes.PipeDirection]::InOut, 1,
            [System.IO.Pipes.PipeTransmissionMode]::Byte, [System.IO.Pipes.PipeOptions]::Asynchronous,
            65536, 65536, $security
        )
    }
    return New-Object System.IO.Pipes.NamedPipeServerStream(
        $Name,
        [System.IO.Pipes.PipeDirection]::InOut,
        1,
        [System.IO.Pipes.PipeTransmissionMode]::Byte,
        [System.IO.Pipes.PipeOptions]::Asynchronous,
        65536,
        65536,
        $security
    )
}

function New-WinToolHelperClientPipe {
    param(
        [Parameter(Mandatory = $true)][string]$Name
    )
    return New-Object System.IO.Pipes.NamedPipeClientStream(
        ".",
        $Name,
        [System.IO.Pipes.PipeDirection]::InOut,
        [System.IO.Pipes.PipeOptions]::Asynchronous
    )
}

function Write-WinToolHelperLine {
    param(
        [Parameter(Mandatory = $true)][System.IO.StreamWriter]$Writer,
        $Value
    )
    $json = ConvertTo-WinToolJsonText -Value $Value
    $one = (($json -replace "\r?\n", " ") -replace "\s+", " ").Trim()
    $Writer.WriteLine($one)
    $Writer.Flush()
}

function Read-WinToolHelperLine {
    param(
        [Parameter(Mandatory = $true)][System.IO.StreamReader]$Reader
    )
    $line = $Reader.ReadLine()
    if ($null -eq $line) {
        return $null
    }
    return (ConvertFrom-WinToolJsonText -Text $line)
}

function Get-WinToolHelperIsolatedSendScript {
    return {
        param($Client, $Operation, $Payload, $TimeoutSeconds)
        if ($null -eq $TimeoutSeconds -or [int]$TimeoutSeconds -le 0) { $TimeoutSeconds = 600 }
        $id = [guid]::NewGuid().ToString("N")
        $message = @{ id = $id; op = [string]$Operation }
        if ($null -ne $Payload) {
            foreach ($key in @($Payload.Keys)) { $message[$key] = $Payload[$key] }
        }
        $json = $message | ConvertTo-Json -Compress -Depth 20
        $Client.Writer.WriteLine($json)
        $Client.Writer.Flush()
        $deadline = [DateTime]::UtcNow.AddSeconds([int]$TimeoutSeconds)
        $logs = New-Object System.Collections.Generic.List[object]
        while ([DateTime]::UtcNow -lt $deadline) {
            $line = $Client.Reader.ReadLine()
            if ($null -eq $line) { throw "helper-closed" }
            $reply = $line | ConvertFrom-Json
            if ([string]$reply.id -ne $id) { continue }
            $kind = [string]$reply.type
            if ($kind -eq "log") {
                $logs.Add([pscustomobject]@{ Level = [string]$reply.level; Message = [string]$reply.message })
                continue
            }
            if ($kind -eq "error") {
                return [pscustomobject]@{ Ok = $false; Result = $null; Message = [string]$reply.message; Logs = $logs.ToArray() }
            }
            return [pscustomobject]@{ Ok = $true; Result = $reply.result; Message = ""; Logs = $logs.ToArray() }
        }
        throw "helper-timeout"
    }
}

function Get-WinToolHelperMessageProperty {
    param(
        $Message,
        [Parameter(Mandatory = $true)][string]$Name
    )
    if ($null -eq $Message) {
        return $null
    }
    if ($Message -is [System.Collections.IDictionary] -and $Message.Contains($Name)) {
        return $Message[$Name]
    }
    $property = $Message.PSObject.Properties[$Name]
    if ($null -ne $property) {
        return $property.Value
    }
    return $null
}

function Test-WinToolHelperConnected {
    $client = $script:WinToolHelperClient
    if ($null -eq $client) {
        return $false
    }
    try {
        return [bool]$client.Pipe.IsConnected
    }
    catch {
        return $false
    }
}

function Close-WinToolHelperClient {
    $client = $script:WinToolHelperClient
    $script:WinToolHelperClient = $null
    if ($null -eq $client) {
        return
    }
    foreach ($name in @("Pipe", "Reader", "Writer")) {
        try {
            if ($null -ne $client.$name) {
                $client.$name.Dispose()
            }
        }
        catch {
            $null = $_.Exception.Message
        }
    }
}

function Stop-WinToolElevatedHelper {
    # Closing the transport wakes an idle host, including a pending read.
    # A shutdown RPC would require the UI to wait for a busy helper to reply.
    Close-WinToolHelperClient
    $process = $script:WinToolHelperProcess
    $script:WinToolHelperProcess = $null
    $script:WinToolHelperPipeName = $null
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
            }
        }
        catch {
            $null = $_.Exception.Message
        }
        try { $process.Dispose() } catch { $null = $_.Exception.Message }
    }
}

function New-WinToolHelperStub {
    param(
        [Parameter(Mandatory = $true)][string]$PipeName,
        [int]$ParentId = $PID
    )
    $directory = Join-Path $env:TEMP "WinTool"
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    Remove-WinToolStaleTempLauncher -Directory $directory
    $encoding = New-Object System.Text.UTF8Encoding $true
    $entry = Resolve-WinToolEntryPath -EntryPath $script:WinToolEntryPath -CommandPath ""
    if (-not [string]::IsNullOrWhiteSpace($entry) -and -not (Test-Path -LiteralPath $entry)) {
        $entry = $null
    }
    if ([string]::IsNullOrWhiteSpace($entry) -and -not [string]::IsNullOrWhiteSpace($script:WinToolSelfText)) {
        $selfPath = Join-Path $directory ("wintool-self-" + [guid]::NewGuid().ToString("N") + ".ps1")
        [System.IO.File]::WriteAllText($selfPath, $script:WinToolSelfText, $encoding)
        $entry = $selfPath
    }
    $working = Get-WinToolWorkingDirectory
    $scriptText = New-WinToolRelaunchScript -WorkingDirectory $working -EntryPath $entry -ApplyProfile "" -Unattended $false -LaunchUrl (Get-WinToolPublishedLaunchUrl) -Hidden $false -HideConsole $true -ShowConsole $false
    $header = New-Object System.Collections.Generic.List[string]
    [void]$header.Add('$env:WINTOOL_HELPER = "1"')
    [void]$header.Add('$env:WINTOOL_HELPER_PIPE = ' + (ConvertTo-WinToolLiteral -Text $PipeName))
    [void]$header.Add('$env:WINTOOL_HELPER_PARENT = ' + (ConvertTo-WinToolLiteral -Text ([string]$ParentId)))
    $scriptText = ($header.ToArray() -join "`r`n") + "`r`n" + $scriptText
    $path = Join-Path $directory ("helper-" + [guid]::NewGuid().ToString("N") + ".ps1")
    [System.IO.File]::WriteAllText($path, $scriptText, $encoding)
    return $path
}

function Start-WinToolHelperProcess {
    param(
        [Parameter(Mandatory = $true)][string]$PipeName
    )
    $executable = Get-WinToolPreferredGuiHostPath
    if ([string]::IsNullOrWhiteSpace($executable)) {
        $executable = Get-WinToolPowerShell7Path
    }
    if ([string]::IsNullOrWhiteSpace($executable)) {
        throw (Get-WinToolText "shell.installPowerShell7Failed")
    }
    $launcherPath = New-WinToolHelperStub -PipeName $PipeName -ParentId $PID
    # Request elevation in a worker; the shell displays consent and the stub hides its console.
    $line = ConvertTo-WinToolArgumentLine -ArgumentList @(Get-WinToolHostArgument -LauncherPath $launcherPath -Hidden $false)
    Write-WinToolLog -Message (Get-WinToolText "shell.needsAdmin") -Level "info"
    Initialize-WinToolProcessPipe
    $start = [WinToolProcessPipe]::StartElevated($executable, $line)
    Wait-WinToolHelperTask -Task $start -Deadline ([DateTime]::UtcNow.AddMinutes(3))
    $process = $start.GetAwaiter().GetResult()
    $script:WinToolHelperProcess = $process
    return $process
}

function Wait-WinToolHelperTask {
    param(
        [Parameter(Mandatory = $true)][System.Threading.Tasks.Task]$Task,
        [Parameter(Mandatory = $true)][datetime]$Deadline,
        $Process
    )
    $window = $script:WinToolWindow
    $uiThread = $null -ne $window -and $window.Dispatcher.CheckAccess()
    $timer = $null
    $content = $null
    try {
        if ($uiThread -and -not $Task.IsCompleted) {
            $content = $window.Content
            $wasEnabled = $content.IsEnabled
            $content.SetCurrentValue([System.Windows.UIElement]::IsEnabledProperty, $false)
            $timer = [System.Windows.Threading.DispatcherTimer]::new()
            $timer.Interval = [TimeSpan]::FromMilliseconds(35)
            $timer.add_Tick({ $timer.Stop(); $frame.Continue = $false })
        }
        while (-not $Task.IsCompleted) {
            if ($script:WinToolShuttingDown -or ($null -ne $Process -and $Process.HasExited)) {
                throw (Get-WinToolText "error.helperFailed")
            }
            if ([DateTime]::UtcNow -ge $Deadline) { throw (Get-WinToolText "error.helperTimeout") }
            if ($null -eq $timer) { Start-Sleep -Milliseconds 35; continue }
            $frame = [System.Windows.Threading.DispatcherFrame]::new()
            $timer.Start()
            [System.Windows.Threading.Dispatcher]::PushFrame($frame)
        }
        if ($script:WinToolShuttingDown) { throw (Get-WinToolText "error.helperFailed") }
    }
    finally {
        if ($null -ne $timer) { $timer.Stop() }
        if ($null -ne $content) { $content.SetCurrentValue([System.Windows.UIElement]::IsEnabledProperty, $wasEnabled) }
    }
}

function Connect-WinToolHelperClient {
    param(
        [Parameter(Mandatory = $true)][string]$PipeName,
        [int]$TimeoutSeconds = 30,
        $Process
    )
    $pipe = New-WinToolHelperClientPipe -Name $PipeName
    $cancel = [System.Threading.CancellationTokenSource]::new()
    try {
        $connect = $pipe.ConnectAsync($TimeoutSeconds * 1000, $cancel.Token)
        Wait-WinToolHelperTask -Task $connect -Deadline ([DateTime]::UtcNow.AddSeconds($TimeoutSeconds)) -Process $Process
        $null = $connect.GetAwaiter().GetResult()
        if ($null -ne $Process) { Assert-WinToolHelperPeer -Pipe $pipe -ProcessId $Process.Id }
        $reader = [System.IO.StreamReader]::new($pipe, [Text.Encoding]::UTF8, $false, 4096, $true)
        $writer = [System.IO.StreamWriter]::new($pipe, [Text.Encoding]::UTF8, 4096, $true)
        $writer.AutoFlush = $true
        $script:WinToolHelperClient = [pscustomobject]@{ Pipe = $pipe; Reader = $reader; Writer = $writer }
        $script:WinToolHelperPipeName = $PipeName
    }
    catch {
        $cancel.Cancel()
        $pipe.Dispose()
        throw
    }
    finally { $cancel.Dispose() }
}

function Assert-WinToolHelperPeer {
    param($Pipe, [int]$ProcessId)
    if (-not ("WinToolPipePeer" -as [type])) {
        Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class WinToolPipePeer {
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out uint pid);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint pid);
}
'@
    }
    [uint32]$peer = 0
    if ($Pipe -is [System.IO.Pipes.NamedPipeServerStream]) {
        $ok = [WinToolPipePeer]::GetNamedPipeClientProcessId($Pipe.SafePipeHandle, [ref]$peer)
    }
    else { $ok = [WinToolPipePeer]::GetNamedPipeServerProcessId($Pipe.SafePipeHandle, [ref]$peer) }
    if (-not $ok -or $ProcessId -le 0 -or $peer -ne $ProcessId) { throw (Get-WinToolText "error.helperFailed") }
}

function Send-WinToolHelperCommand {
    param(
        [Parameter(Mandatory = $true)][string]$Operation,
        $Payload,
        [int]$TimeoutSeconds = 600,
        $Client
    )
    if ($null -eq $Client) {
        $Client = $script:WinToolHelperClient
    }
    $connected = $false
    try { $connected = [bool]$Client.Pipe.IsConnected } catch { $connected = $false }
    if (-not $connected) {
        throw (Get-WinToolText "error.helperFailed")
    }
    $id = [guid]::NewGuid().ToString("N")
    $message = @{
        id   = $id
        op   = $Operation
    }
    if ($null -ne $Payload) {
        foreach ($key in @($Payload.Keys)) {
            $message[$key] = $Payload[$key]
        }
    }
    Write-WinToolHelperLine -Writer $Client.Writer -Value $message
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $logs = New-Object System.Collections.Generic.List[object]
    while ([DateTime]::UtcNow -lt $deadline) {
        $read = $Client.Reader.ReadLineAsync()
        try {
            Wait-WinToolHelperTask -Task $read -Deadline $deadline -Process $script:WinToolHelperProcess
            $line = $read.GetAwaiter().GetResult()
        }
        catch {
            $Client.Pipe.Dispose()
            throw
        }
        if ($null -eq $line) {
            throw (Get-WinToolText "error.helperFailed")
        }
        $reply = ConvertFrom-WinToolJsonText -Text $line
        $replyId = [string](Get-WinToolHelperMessageProperty -Message $reply -Name "id")
        if ($replyId -ne $id) {
            continue
        }
        $kind = [string](Get-WinToolHelperMessageProperty -Message $reply -Name "type")
        if ($kind -eq "log") {
            $level = [string](Get-WinToolHelperMessageProperty -Message $reply -Name "level")
            $text = [string](Get-WinToolHelperMessageProperty -Message $reply -Name "message")
            $logs.Add([pscustomobject]@{ Level = $level; Message = $text })
            if ($null -ne $script:WinToolHelperClientLogSink) {
                & $script:WinToolHelperClientLogSink $text $level
            }
            else {
                $useLevel = $level
                if ($useLevel -notin @("info", "ok", "warn", "error")) {
                    $useLevel = "info"
                }
                Write-WinToolLog -Message $text -Level $useLevel
            }
            continue
        }
        if ($kind -eq "error") {
            $errorText = [string](Get-WinToolHelperMessageProperty -Message $reply -Name "message")
            return [pscustomobject]@{
                Ok      = $false
                Result  = $null
                Message = $errorText
                Logs    = $logs.ToArray()
            }
        }
        return [pscustomobject]@{
            Ok      = $true
            Result  = (Get-WinToolHelperMessageProperty -Message $reply -Name "result")
            Message = ""
            Logs    = $logs.ToArray()
        }
    }
    throw (Get-WinToolText "error.helperFailed")
}

function Request-WinToolElevatedHelper {
    if (Test-WinToolAdministrator) {
        return $true
    }
    if ($script:WinToolHelperStarting -or $script:WinToolShuttingDown) { return $false }
    if (Test-WinToolHelperConnected) {
        return $true
    }
    if (-not (Test-WinToolWindows)) {
        Write-WinToolLog -Message (Get-WinToolText "error.helperFailed") -Level "error"
        return $false
    }
    Close-WinToolHelperClient
    $pipeName = "WinTool.Hinrikao.Helper." + [guid]::NewGuid().ToString("N")
    $script:WinToolHelperPipeName = $pipeName
    try {
        $script:WinToolHelperStarting = $true
        $process = Start-WinToolHelperProcess -PipeName $pipeName
        Connect-WinToolHelperClient -PipeName $pipeName -Process $process
        $ping = Send-WinToolHelperCommand -Operation "ping" -TimeoutSeconds 30
        if (-not [bool]$ping.Ok) {
            throw (Get-WinToolText "error.helperFailed")
        }
        return $true
    }
    catch {
        $record = $_
        Stop-WinToolElevatedHelper
        if ($script:WinToolShuttingDown) { return $false }
        $text = Get-WinToolElevationFailureText -ErrorRecord $record
        $code = 0
        $exception = $record.Exception
        while ($null -ne $exception) {
            if ($exception -is [System.ComponentModel.Win32Exception]) {
                $code = [int]$exception.NativeErrorCode
                break
            }
            $exception = $exception.InnerException
        }
        if ($code -eq 1223) {
            $text = Get-WinToolText "error.helperUacCanceled"
        }
        elseif ([string]$record.Exception.Message -notmatch 'helperFailed|could not start the administrator helper') {
            if ([string]$record.Exception.Message -match 'canceled|cancelled|1223') {
                $text = Get-WinToolText "error.helperUacCanceled"
            }
            else {
                $text = Get-WinToolText "error.helperFailed"
                if (-not [string]::IsNullOrWhiteSpace([string]$record.Exception.Message)) {
                    $text += " " + [string]$record.Exception.Message
                }
            }
        }
        else {
            $text = [string]$record.Exception.Message
        }
        Write-WinToolLog -Message $text -Level "warn"
        try {
            Sync-WinToolStatus -Text $text
        }
        catch {
            $null = $_.Exception.Message
        }
        return $false
    }
    finally { $script:WinToolHelperStarting = $false }
}

function Invoke-WinToolHelperPlan {
    param($Step)
    $payload = @{
        steps = @($Step)
    }
    $result = Send-WinToolHelperCommand -Operation "invoke-plan" -Payload $payload
    if (-not [bool]$result.Ok) {
        $message = [string]$result.Message
        if ([string]::IsNullOrWhiteSpace($message)) {
            $message = Get-WinToolText "error.helperFailed"
        }
        Write-WinToolLog -Message $message -Level "error"
    }
    return $result
}

function Invoke-WinToolHelperTweakChange {
    param(
        $TweakId,
        [string]$Direction
    )
    $payload = @{
        tweakId   = [string]$TweakId
        direction = [string]$Direction
    }
    return (Send-WinToolHelperCommand -Operation "invoke-tweak" -Payload $payload)
}

function Start-WinToolHelperScriptJob {
    param(
        [Parameter(Mandatory = $true)][string]$Factory,
        [object[]]$Argument
    )
    return (Start-WinToolHelperScriptJobLocal -Factory $Factory -Argument $Argument)
}

function Start-WinToolHelperScriptJobLocal {
    param(
        [Parameter(Mandatory = $true)][string]$Factory,
        [object[]]$Argument
    )
    $sync = [hashtable]::Synchronized(@{
        Done  = $false
        Ok    = $false
        Error = $null
    })
    $thread = [System.Threading.Thread]::new({
            param($State)
            try {
                $payload = @{ factory = [string]$State.Factory }
                if ($null -ne $State.Argument) {
                    $payload["argument"] = @($State.Argument)
                }
                $result = Send-WinToolHelperCommand -Operation "run-script" -Payload $payload
                if ([bool]$result.Ok) {
                    $State.Sync.Ok = $true
                    $value = $result.Result
                    if ($value -is [System.Collections.IDictionary]) {
                        foreach ($key in @($value.Keys)) {
                            $State.Sync[$key] = $value[$key]
                        }
                    }
                    elseif ($null -ne $value -and $null -ne $value.PSObject) {
                        foreach ($property in $value.PSObject.Properties) {
                            $State.Sync[$property.Name] = $property.Value
                        }
                    }
                }
                else {
                    $State.Sync.Error = [string]$result.Message
                }
            }
            catch {
                $State.Sync.Error = $_.Exception.Message
            }
            finally {
                $State.Sync.Done = $true
            }
        })
    # PowerShell 5.1 scriptblocks used as ThreadStart cannot take param this
    # way reliably. Use a runspace that is created from this session.
    $runspace = [runspacefactory]::CreateRunspace($Host)
    $runspace.Open()
    $powershell = [powershell]::Create()
    $powershell.Runspace = $runspace
    $null = $thread
    $script:WinToolHelperJobState = @{
        Sync     = $sync
        Factory  = $Factory
        Argument = @($Argument)
    }
    [void]$powershell.AddScript({
            param($Send, $Sync, $Factory, $Argument, $Client)
            $ErrorActionPreference = "Stop"
            try {
                $payload = @{ factory = [string]$Factory }
                if ($null -ne $Argument) { $payload["argument"] = @($Argument) }
                $result = & $Send $Client "run-script" $payload 600
                if ([bool]$result.Ok) {
                    $Sync.Ok = $true
                    $value = $result.Result
                    if ($value -is [System.Collections.IDictionary]) {
                        foreach ($key in @($value.Keys)) { $Sync[$key] = $value[$key] }
                    }
                    elseif ($null -ne $value) {
                        foreach ($property in $value.PSObject.Properties) { $Sync[$property.Name] = $property.Value }
                    }
                }
                else {
                    $Sync.Error = [string]$result.Message
                }
            }
            catch {
                $Sync.Error = $_.Exception.Message
            }
            finally {
                $Sync.Done = $true
            }
        })
    [void]$powershell.AddArgument((Get-WinToolHelperIsolatedSendScript))
    [void]$powershell.AddArgument($sync)
    [void]$powershell.AddArgument($Factory)
    [void]$powershell.AddArgument(@($Argument))
    [void]$powershell.AddArgument($script:WinToolHelperClient)
    [void]$powershell.BeginInvoke()
    return [pscustomobject]@{
        PowerShell = $powershell
        Handle     = $null
        Sync       = $sync
        Runspace   = $runspace
    }
}

function Start-WinToolPrivilegedScriptJob {
    param(
        [Parameter(Mandatory = $true)][string]$Factory,
        [object[]]$Argument
    )
    $scriptText = & $Factory
    if (Test-WinToolAdministrator) {
        return (Start-WinToolScriptJob -ScriptText $scriptText -Argument $Argument)
    }
    if (-not (Request-WinToolElevatedHelper)) {
        $sync = [hashtable]::Synchronized(@{
            Done  = $true
            Ok    = $false
            Error = (Get-WinToolText "error.helperUacCanceled")
        })
        return [pscustomobject]@{
            PowerShell = $null
            Handle     = $null
            Sync       = $sync
            Runspace   = $null
        }
    }
    return (Start-WinToolHelperScriptJobLocal -Factory $Factory -Argument $Argument)
}

function Start-WinToolHelperRestorePointJob {
    param(
        [string]$Description = (Get-WinToolText "msg.wintool-before-tweaks")
    )
    if (-not (Request-WinToolElevatedHelper)) {
        return [pscustomobject]@{
            PowerShell = $null
            Handle     = $null
            Sync       = [hashtable]::Synchronized(@{
                Done  = $true
                Ok    = $false
                Error = (Get-WinToolText "error.helperUacCanceled")
            })
            Runspace   = $null
        }
    }
    $sync = [hashtable]::Synchronized(@{
        Done  = $false
        Ok    = $false
        Error = $null
    })
    $runspace = [runspacefactory]::CreateRunspace($Host)
    $runspace.Open()
    $powershell = [powershell]::Create()
    $powershell.Runspace = $runspace
    [void]$powershell.AddScript({
            param($Send, $Sync, $Description, $Client)
            try {
                $result = & $Send $Client "restore-point" @{ description = [string]$Description } 180
                $Sync.Ok = [bool]$result.Ok
                if (-not $Sync.Ok) {
                    $Sync.Error = [string]$result.Message
                }
            }
            catch {
                $Sync.Error = $_.Exception.Message
            }
            finally {
                $Sync.Done = $true
            }
        })
    [void]$powershell.AddArgument((Get-WinToolHelperIsolatedSendScript))
    [void]$powershell.AddArgument($sync)
    [void]$powershell.AddArgument($Description)
    [void]$powershell.AddArgument($script:WinToolHelperClient)
    [void]$powershell.BeginInvoke()
    return [pscustomobject]@{
        PowerShell = $powershell
        Handle     = $null
        Sync       = $sync
        Runspace   = $runspace
    }
}

function Start-WinToolHelperPlanAsync {
    param(
        $Step,
        [Parameter(Mandatory = $true)][string]$DoneMessage,
        [string]$AfterDone,
        [switch]$Update
    )
    $null = $Update
    $queue = New-Object System.Collections.Concurrent.ConcurrentQueue[string]
    $script:WinToolState.Run = @{
        Steps       = @($Step)
        Index       = -1
        Process     = $null
        Queue       = $queue
        StepLog     = New-Object System.Collections.Generic.List[string]
        ExitHandled = $false
        Cancel      = $false
        DoneMessage = $DoneMessage
        AfterDone   = $AfterDone
        SkipZsh     = $false
        Update      = $false
        Tally       = $null
        Cache       = $null
    }
    Start-WinToolActivity -Title $DoneMessage | Out-Null
    Sync-WinToolBusyState -Busy $true
    Enable-WinToolLogPump
    Sync-WinToolProgress -Value 0 -Text (Get-WinToolText "shell.helperStarting") -Indeterminate $true
    $sync = [hashtable]::Synchronized(@{
        Done    = $false
        Ok      = $false
        Error   = $null
        Message = ""
    })
    $runspace = [runspacefactory]::CreateRunspace($Host)
    $runspace.Open()
    $powershell = [powershell]::Create()
    $powershell.Runspace = $runspace
    # Keep logging on this session: the send function is invoked from the
    # helper client in the job; log lines are forwarded below via the result.
    [void]$powershell.AddScript({
            param($Send, $Sync, $Steps, $Client)
            try {
                $result = & $Send $Client "invoke-plan" @{ steps = $Steps } 3600
                $Sync.Ok = [bool]$result.Ok
                $Sync.Message = [string]$result.Message
                if ($null -ne $result.Logs) {
                    $Sync.Logs = @($result.Logs)
                }
            }
            catch {
                $Sync.Error = $_.Exception.Message
                $Sync.Ok = $false
            }
            finally {
                $Sync.Done = $true
            }
        })
    [void]$powershell.AddArgument((Get-WinToolHelperIsolatedSendScript))
    [void]$powershell.AddArgument($sync)
    [void]$powershell.AddArgument(@($Step))
    [void]$powershell.AddArgument($script:WinToolHelperClient)
    [void]$powershell.BeginInvoke()
    $script:WinToolState.HelperPlanJob = [pscustomobject]@{
        PowerShell = $powershell
        Handle     = $null
        Sync       = $sync
        Runspace   = $runspace
        AfterDone  = $AfterDone
    }
}

function Complete-WinToolHelperPlanJob {
    $job = $script:WinToolState.HelperPlanJob
    if ($null -eq $job) {
        return
    }
    $ok = [bool]$job.Sync.Ok
    $errorMessage = [string]$job.Sync.Error
    if ([string]::IsNullOrWhiteSpace($errorMessage)) {
        $errorMessage = [string]$job.Sync.Message
    }
    foreach ($entry in @($job.Sync.Logs)) {
        if ($null -eq $entry) { continue }
        $level = [string]$entry.Level
        $text = [string]$entry.Message
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        if ($level -notin @("info", "ok", "warn", "error")) { $level = "info" }
        Write-WinToolLog -Message $text -Level $level
    }
    $after = [string]$job.AfterDone
    try { Stop-WinToolThread -Job $job } catch { $null = $_.Exception.Message }
    $script:WinToolState.HelperPlanJob = $null
    if (-not $ok) {
        if ([string]::IsNullOrWhiteSpace($errorMessage)) {
            $errorMessage = Get-WinToolText "error.helperFailed"
        }
        Complete-WinToolPlan -Message $errorMessage
        return
    }
    $message = [string]$script:WinToolState.Run.DoneMessage
    Complete-WinToolPlan -Message $message
    if (-not [string]::IsNullOrWhiteSpace($after)) {
        try { & $after } catch { Write-WinToolLog -Message $_.Exception.Message -Level "warn" }
    }
}

function Invoke-WinToolHelperHostCommand {
    param($Message, [System.IO.StreamWriter]$Writer)
    $id = [string](Get-WinToolHelperMessageProperty -Message $Message -Name "id")
    $op = [string](Get-WinToolHelperMessageProperty -Message $Message -Name "op")
    try {
        switch ($op) {
            "ping" {
                Write-WinToolHelperLine -Writer $Writer -Value @{ id = $id; type = "ok"; result = "pong" }
            }
            "shutdown" {
                Write-WinToolHelperLine -Writer $Writer -Value @{ id = $id; type = "ok"; result = "bye" }
                return "shutdown"
            }
            "invoke-plan" {
                $steps = @(Get-WinToolHelperMessageProperty -Message $Message -Name "steps")
                $script:WinToolHelperLogCallback = {
                    param($Text, $Level)
                    Write-WinToolHelperLine -Writer $Writer -Value @{ id = $id; type = "log"; level = $Level; message = $Text }
                }
                try {
                    Invoke-WinToolPlan -Step $steps | Out-Null
                    Write-WinToolHelperLine -Writer $Writer -Value @{ id = $id; type = "ok"; result = "done" }
                }
                finally {
                    $script:WinToolHelperLogCallback = $null
                }
            }
            "invoke-tweak" {
                $tweakId = [string](Get-WinToolHelperMessageProperty -Message $Message -Name "tweakId")
                $direction = [string](Get-WinToolHelperMessageProperty -Message $Message -Name "direction")
                $catalog = @(Get-WinToolNote -Object (Get-WinToolTweakCatalog) -Name "tweaks" -Default @())
                $tweak = $catalog | Where-Object { [string]$_.id -eq $tweakId } | Select-Object -First 1
                if ($null -eq $tweak) {
                    throw (Get-WinToolText "error.helperUnknownTweak" $tweakId)
                }
                $script:WinToolHelperLogCallback = {
                    param($Text, $Level)
                    Write-WinToolHelperLine -Writer $Writer -Value @{ id = $id; type = "log"; level = $Level; message = $Text }
                }
                try {
                    Invoke-WinToolTweakChange -Tweak $tweak -Direction $direction -RestartExplorer $true
                    Write-WinToolHelperLine -Writer $Writer -Value @{ id = $id; type = "ok"; result = "done" }
                }
                finally {
                    $script:WinToolHelperLogCallback = $null
                }
            }
            "restore-point" {
                $description = [string](Get-WinToolHelperMessageProperty -Message $Message -Name "description")
                Invoke-WinToolRestorePoint -Description $description
                Write-WinToolHelperLine -Writer $Writer -Value @{ id = $id; type = "ok"; result = "done" }
            }
            "run-script" {
                $factory = [string](Get-WinToolHelperMessageProperty -Message $Message -Name "factory")
                if (-not (Test-WinToolHelperFactoryAllowed -Name $factory)) {
                    throw (Get-WinToolText "error.helperUnknownFactory" $factory)
                }
                $command = Get-Command -Name $factory -ErrorAction Stop
                $scriptText = & $command
                $argument = @(Get-WinToolHelperMessageProperty -Message $Message -Name "argument")
                $sync = @{
                    Done  = $false
                    Ok    = $false
                    Error = $null
                }
                $body = [scriptblock]::Create($scriptText)
                $invokeArgs = New-Object System.Collections.Generic.List[object]
                $invokeArgs.Add($sync)
                foreach ($item in @($argument)) {
                    $invokeArgs.Add($item)
                }
                $null = & $body @($invokeArgs.ToArray())
                if (-not [bool]$sync.Ok) {
                    $reason = [string]$sync.Error
                    if ([string]::IsNullOrWhiteSpace($reason)) { $reason = Get-WinToolText "error.helperScriptFailed" }
                    throw $reason
                }
                $result = @{}
                foreach ($key in @($sync.Keys)) {
                    if ($key -in @("Done")) { continue }
                    $result[$key] = $sync[$key]
                }
                Write-WinToolHelperLine -Writer $Writer -Value @{ id = $id; type = "ok"; result = $result }
            }
            default {
                throw (Get-WinToolText "error.helperUnknownOperation" $op)
            }
        }
    }
    catch {
        Write-WinToolHelperLine -Writer $Writer -Value @{ id = $id; type = "error"; message = $_.Exception.Message }
    }
    return "ok"
}

function Test-WinToolHelperParentAlive {
    param([int]$ParentId)
    if ($ParentId -le 0) {
        return $true
    }
    $process = Get-Process -Id $ParentId -ErrorAction SilentlyContinue
    return ($null -ne $process)
}

function Invoke-WinToolElevatedHelperHost {
    if (-not (Test-WinToolAdministrator)) {
        throw (Get-WinToolText "error.helperFailed")
    }
    $pipeName = Get-WinToolHelperPipeName
    if ([string]::IsNullOrWhiteSpace($pipeName)) {
        throw (Get-WinToolText "error.helperFailed")
    }
    $parentId = 0
    [void][int]::TryParse([string]$env:WINTOOL_HELPER_PARENT, [ref]$parentId)
    if ((Get-WinToolCurrentConsoleMode) -eq "hide") {
        Hide-WinToolConsole
    }
    $pipe = New-WinToolHelperServerPipe -Name $pipeName
    try {
        $wait = $pipe.BeginWaitForConnection($null, $null)
        $deadline = [DateTime]::UtcNow.AddSeconds(40)
        while (-not $wait.IsCompleted) {
            if ([DateTime]::UtcNow -ge $deadline -or -not (Test-WinToolHelperParentAlive -ParentId $parentId)) {
                return
            }
            Start-Sleep -Milliseconds 200
        }
        $pipe.EndWaitForConnection($wait)
        Assert-WinToolHelperPeer -Pipe $pipe -ProcessId $parentId
        $reader = New-Object System.IO.StreamReader($pipe, [System.Text.Encoding]::UTF8, $false, 4096, $true)
        $writer = New-Object System.IO.StreamWriter($pipe, [System.Text.Encoding]::UTF8, 4096, $true)
        $writer.AutoFlush = $true
        try {
            while ($pipe.IsConnected) {
                if (-not (Test-WinToolHelperParentAlive -ParentId $parentId)) {
                    break
                }
                $message = Read-WinToolHelperLine -Reader $reader
                if ($null -eq $message) {
                    break
                }
                $status = Invoke-WinToolHelperHostCommand -Message $message -Writer $writer
                if ($status -eq "shutdown") {
                    break
                }
            }
        }
        finally {
            try { $writer.Dispose() } catch { $null = $_.Exception.Message }
            try { $reader.Dispose() } catch { $null = $_.Exception.Message }
        }
    }
    finally {
        try { $pipe.Dispose() } catch { $null = $_.Exception.Message }
        Remove-WinToolHiddenConsole
    }
}

# In-process pipe pair for tests (same privilege, no UAC).
function Invoke-WinToolHelperRoundTrip {
    param(
        [int]$TimeoutSeconds = 30
    )
    if (-not (Test-WinToolWindows)) {
        return $null
    }
    $name = "WinTool.Hinrikao.Test." + [guid]::NewGuid().ToString("N")
    $server = New-WinToolHelperServerPipe -Name $name
    try {
        $accept = $server.WaitForConnectionAsync()
        Connect-WinToolHelperClient -PipeName $name -TimeoutSeconds $TimeoutSeconds
        $null = $accept.GetAwaiter().GetResult()
        $reader = [System.IO.StreamReader]::new($server)
        $writer = [System.IO.StreamWriter]::new($server)
        try {
            $id = [guid]::NewGuid().ToString("N")
            Write-WinToolHelperLine -Writer $script:WinToolHelperClient.Writer -Value @{ id = $id; op = "ping" }
            $request = Read-WinToolHelperLine -Reader $reader
            $null = Invoke-WinToolHelperHostCommand -Message $request -Writer $writer
            $response = Read-WinToolHelperLine -Reader $script:WinToolHelperClient.Reader
            return [pscustomobject]@{ Ok = $response.type -eq "ok" -and $response.id -eq $id; Result = $response.result }
        }
        finally { $writer.Dispose(); $reader.Dispose() }
    }
    finally { Close-WinToolHelperClient; $server.Dispose() }
}
