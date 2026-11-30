# Recipe.psm1 - the ONE executor for install steps (CONTRACTS.md, "steps-attempt-<n>.json and recipe").
# Invoke-PiRecipeSteps runs a list of steps on THIS PC. Every OS action goes through a small command
# layer (Invoke-PiOs) so tests can replace single actions with Set-PiOsOverride. There is no environment
# switch: production always uses the real actions.
# PowerShell 5.1, pure ASCII, no BOM.
Set-StrictMode -Version 2.0

Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -DisableNameChecking

# ---------------------------------------------------------------------------------------------
# Command layer
# ---------------------------------------------------------------------------------------------
$script:OsOverride = @{}
$script:DryRunActive = $false

# Actions that only read. Everything else changes the PC and is refused while a dry run is active.
$script:OsReadOnly = @('GetPrinter', 'GetPrinters', 'GetDriverNames', 'GetPort', 'GetDriverStoreNames',
    'GetMachineConnection', 'GetUninstallEntries', 'GetUsbPrintDevices', 'GetUsbQueues', 'GetUsbPorts',
    'GetPrintConfiguration', 'GetSignedInUser', 'GetLastLoggedOnUser', 'GetPrintJobs', 'GetScannerNames',
    'GetPrinterStatus', 'Ask', 'Sleep', 'OpenUrl')

$script:OsDefault = @{}

$script:OsDefault['Ask'] = { param($a) return (Read-PiAnswer -Question ([string]$a.Question)) }
$script:OsDefault['Sleep'] = { param($a) Start-Sleep -Seconds ([int]$a.Seconds) }
$script:OsDefault['OpenUrl'] = {
    # Opens an https page in the signed-in user's normal browser. This tool runs elevated; handing the address to
    # explorer.exe lets the running (non-elevated) shell open it. Never Start-Process on the address itself.
    param($a)
    $u = [string]$a.Url
    if ($u -notmatch '^https://[^\s"]+$') { return $false }
    Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $u + '"')
    return $true
}

$script:OsDefault['GetPrinter'] = {
    param($a)
    $p = Get-Printer -Name ([string]$a.Name) -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $null }
    return [pscustomobject]@{ Name = [string]$p.Name; DriverName = [string]$p.DriverName; PortName = [string]$p.PortName }
}
$script:OsDefault['GetPrinters'] = {
    param($a)
    foreach ($p in @(Get-Printer -ErrorAction SilentlyContinue)) {
        [pscustomobject]@{ Name = [string]$p.Name; DriverName = [string]$p.DriverName; PortName = [string]$p.PortName; PrinterStatus = [string]$p.PrinterStatus }
    }
}
$script:OsDefault['GetDriverNames'] = {
    param($a)
    foreach ($d in @(Get-PrinterDriver -ErrorAction SilentlyContinue)) { [string]$d.Name }
}
$script:OsDefault['GetPort'] = {
    param($a)
    return [bool](Get-PrinterPort -Name ([string]$a.Name) -ErrorAction SilentlyContinue)
}
$script:OsDefault['GetDriverStoreNames'] = {
    param($a)
    # Locale independent: only the oemNN.inf tokens are read from pnputil's text.
    $txt = (& pnputil.exe /enum-drivers 2>&1 | Out-String)
    foreach ($m in [regex]::Matches($txt, '(?i)\boem\d+\.inf\b')) { $m.Value.ToLowerInvariant() }
}
$script:OsDefault['StageInf'] = {
    param($a)
    $out = (& pnputil.exe /add-driver ([string]$a.Inf) 2>&1 | Out-String)
    return [pscustomobject]@{ ExitCode = [int]$LASTEXITCODE; Output = $out }
}
$script:OsDefault['DeleteDriverStore'] = {
    param($a)
    $out = (& pnputil.exe /delete-driver ([string]$a.Name) 2>&1 | Out-String)
    return [pscustomobject]@{ ExitCode = [int]$LASTEXITCODE; Output = $out }
}
$script:OsDefault['AddPrinterDriver'] = {
    param($a)
    if ($a.InfPath) { Add-PrinterDriver -Name ([string]$a.Name) -InfPath ([string]$a.InfPath) -ErrorAction Stop }
    else { Add-PrinterDriver -Name ([string]$a.Name) -ErrorAction Stop }
}
$script:OsDefault['RemovePrinterDriver'] = { param($a) Remove-PrinterDriver -Name ([string]$a.Name) -ErrorAction Stop }
$script:OsDefault['AddTcpIpPort'] = {
    param($a)
    if ([string]$a.Protocol -ieq 'Lpr') {
        # SNMP is left at the Windows default here; SetPortSnmp turns it off afterwards.
        Add-PrinterPort -Name ([string]$a.Name) -LprHostAddress ([string]$a.Address) -LprQueueName ([string]$a.LprQueue) -ErrorAction Stop
    } else {
        Add-PrinterPort -Name ([string]$a.Name) -PrinterHostAddress ([string]$a.Address) -PortNumber ([uint32]$a.PortNumber) -ErrorAction Stop
    }
}
$script:OsDefault['SetPortSnmp'] = {
    param($a)
    # Returns the SNMP state after the change ($true = still enabled).
    $n = [string]$a.Name
    $cim = Get-CimInstance -ClassName Win32_TCPIPPrinterPort -Filter ("Name='{0}'" -f $n.Replace("'", "''")) -ErrorAction Stop
    if ($cim -and ([bool]$cim.SNMPEnabled) -ne [bool]$a.Enabled) {
        Set-CimInstance -InputObject $cim -Property @{ SNMPEnabled = [bool]$a.Enabled } -ErrorAction Stop
        $cim = Get-CimInstance -ClassName Win32_TCPIPPrinterPort -Filter ("Name='{0}'" -f $n.Replace("'", "''")) -ErrorAction Stop
    }
    return [bool]$cim.SNMPEnabled
}
$script:OsDefault['RemovePort'] = { param($a) Remove-PrinterPort -Name ([string]$a.Name) -ErrorAction Stop }
$script:OsDefault['AddPrinter'] = {
    param($a)
    Add-Printer -Name ([string]$a.Name) -DriverName ([string]$a.DriverName) -PortName ([string]$a.PortName) -ErrorAction Stop
}
$script:OsDefault['RemovePrinter'] = { param($a) Remove-Printer -Name ([string]$a.Name) -ErrorAction Stop }
$script:OsDefault['RenamePrinter'] = { param($a) Rename-Printer -Name ([string]$a.Name) -NewName ([string]$a.NewName) -ErrorAction Stop }
$script:OsDefault['AddIppPrinter'] = {
    param($a)
    $url = ConvertTo-PiIppHttpUrl -Uri ([string]$a.Uri)
    $hasIpp = (Get-Command Add-Printer).Parameters.ContainsKey('IppURL')
    if ($hasIpp) {
        Add-Printer -Name ([string]$a.Name) -IppURL $url -ErrorAction Stop
    } else {
        # Older Windows 10: the connection form accepts the URL and names the queue itself; rename it.
        $before = @(Get-Printer | ForEach-Object { $_.Name })
        Add-Printer -ConnectionName $url -ErrorAction Stop
        $new = @(Get-Printer | Where-Object { $before -notcontains $_.Name } | Select-Object -First 1)
        if ($new.Count -eq 0) { throw 'IPP printer was added but its queue was not found' }
        if ($new[0].Name -ne [string]$a.Name) { Rename-Printer -Name $new[0].Name -NewName ([string]$a.Name) -ErrorAction Stop }
    }
}
$script:OsDefault['GetMachineConnection'] = {
    param($a)
    $p = [string]$a.Path
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print\Connections\' + $p.Replace('\', ',')
    return (Test-Path -LiteralPath $key)
}
$script:OsDefault['AddConnectionAsAdmin'] = { param($a) Add-Printer -ConnectionName ([string]$a.Path) -ErrorAction Stop }
$script:OsDefault['PrintUiGa'] = {
    param($a)
    & rundll32.exe printui.dll,PrintUIEntry /ga ('/n' + [string]$a.Path)
    return [int]$LASTEXITCODE
}
$script:OsDefault['PrintUiGd'] = {
    param($a)
    & rundll32.exe printui.dll,PrintUIEntry /gd ('/n' + [string]$a.Path)
    return [int]$LASTEXITCODE
}
$script:OsDefault['RestartSpooler'] = {
    param($a)
    Restart-Service -Name Spooler -Force -ErrorAction Stop
    Start-Sleep -Seconds 3
}
$script:OsDefault['GetUninstallEntries'] = {
    param($a)
    $roots = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        foreach ($k in @(Get-ChildItem -LiteralPath $r -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $p) { continue }
            $dn = ''; if ($p.PSObject.Properties['DisplayName']) { $dn = [string]$p.DisplayName }
            if (-not $dn) { continue }
            $us = ''
            if ($p.PSObject.Properties['QuietUninstallString'] -and $p.QuietUninstallString) { $us = [string]$p.QuietUninstallString }
            elseif ($p.PSObject.Properties['UninstallString'] -and $p.UninstallString) { $us = [string]$p.UninstallString }
            [pscustomobject]@{ Key = ($r + '\' + $k.PSChildName); DisplayName = $dn; UninstallString = $us }
        }
    }
}
$script:OsDefault['RunProcess'] = {
    param($a)
    $sp = @{ FilePath = [string]$a.File; PassThru = $true }
    if ([string]$a.Args) { $sp['ArgumentList'] = [string]$a.Args }
    if (-not $a.Interactive) { $sp['WindowStyle'] = 'Hidden' }
    $p = Start-Process @sp
    $ms = 30 * 60 * 1000
    if ($a.TimeoutSec) { $ms = [int]$a.TimeoutSec * 1000 }
    if (-not $p.WaitForExit($ms)) { try { $p.Kill() } catch { }; return -1 }
    return [int]$p.ExitCode
}
$script:OsDefault['RunUninstall'] = {
    param($a)
    # The recorded uninstall string is run through cmd; msiexec /I strings are turned into /X.
    $s = [string]$a.UninstallString
    if ($s -match '(?i)msiexec' -and $s -match '(?i)/I') { $s = ($s -replace '(?i)/I', '/X') }
    if ($s -match '(?i)msiexec' -and $s -notmatch '(?i)/q') { $s += ' /qn /norestart' }
    $p = Start-Process -FilePath $env:ComSpec -ArgumentList ('/c "' + $s + '"') -WindowStyle Hidden -PassThru
    if (-not $p.WaitForExit(30 * 60 * 1000)) { try { $p.Kill() } catch { }; return -1 }
    return [int]$p.ExitCode
}
$script:OsDefault['GetUsbPrintDevices'] = {
    param($a)
    foreach ($d in @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue)) {
        $id = [string]$d.InstanceId
        if ($id -like 'USBPRINT\*' -or ($id -like 'USB\*' -and (([string]$d.Class) -eq 'Printer' -or ([string]$d.Class) -eq 'Image'))) {
            [pscustomobject]@{ Name = [string]$d.FriendlyName; InstanceId = $id }
        }
    }
}
$script:OsDefault['GetUsbPorts'] = {
    param($a)
    foreach ($p in @(Get-PrinterPort -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'USB*' -or $_.Name -like 'DOT4*' })) { [string]$p.Name }
}
$script:OsDefault['GetUsbQueues'] = {
    param($a)
    foreach ($p in @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.PortName -like 'USB*' -or $_.PortName -like 'DOT4*' })) {
        [pscustomobject]@{ Name = [string]$p.Name; DriverName = [string]$p.DriverName; PortName = [string]$p.PortName }
    }
}
$script:OsDefault['GetPrintConfiguration'] = {
    param($a)
    $c = Get-PrintConfiguration -PrinterName ([string]$a.Queue) -ErrorAction Stop
    return [pscustomobject]@{ PaperSize = [string]$c.PaperSize; DuplexingMode = [string]$c.DuplexingMode }
}
$script:OsDefault['SetPrintConfiguration'] = {
    param($a)
    $sp = @{ PrinterName = [string]$a.Queue; ErrorAction = 'Stop' }
    if ([string]$a.PaperSize) { $sp['PaperSize'] = [string]$a.PaperSize }
    if ([string]$a.DuplexingMode) { $sp['DuplexingMode'] = [string]$a.DuplexingMode }
    Set-PrintConfiguration @sp
}
$script:OsDefault['GetSignedInUser'] = { param($a) return (Get-PiSignedInUser) }
$script:OsDefault['GetLastLoggedOnUser'] = {
    param($a)
    try {
        return [string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\LogonUI' -Name LastLoggedOnUser -ErrorAction Stop).LastLoggedOnUser
    } catch { return '' }
}
$script:OsDefault['RunUserTask'] = {
    # One-time task that runs as the signed-in user (interactive logon, no password), waits, reads the
    # result and deletes the task. Returns @{ Ok; Message }.
    param($a)
    $name = [string]$a.TaskName
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes([string]$a.Script))
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand ' + $enc)
    $pri = New-ScheduledTaskPrincipal -UserId ([string]$a.User) -LogonType Interactive -RunLevel Limited
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    try {
        Register-ScheduledTask -TaskName $name -Action $act -Principal $pri -Settings $set -Force -ErrorAction Stop | Out-Null
        $started = Get-Date
        Start-ScheduledTask -TaskName $name -ErrorAction Stop
        $deadline = (Get-Date).AddSeconds(60)
        $result = $null
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 700
            $t = Get-ScheduledTask -TaskName $name -ErrorAction Stop
            $i = Get-ScheduledTaskInfo -TaskName $name -ErrorAction Stop
            if ([string]$t.State -eq 'Ready' -and $i.LastRunTime -ge $started.AddSeconds(-2)) { $result = [int64]$i.LastTaskResult; break }
        }
        if ($null -eq $result) { return [pscustomobject]@{ Ok = $false; Message = 'the task did not finish in 60 seconds' } }
        if ($result -eq 0) { return [pscustomobject]@{ Ok = $true; Message = '' } }
        return [pscustomobject]@{ Ok = $false; Message = ('the task ended with result {0}' -f $result) }
    } catch {
        return [pscustomobject]@{ Ok = $false; Message = $_.Exception.Message }
    } finally {
        try { Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue } catch { }
    }
}
$script:OsDefault['RegisterLogonTask'] = {
    param($a)
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes([string]$a.Script))
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand ' + $enc)
    $trg = New-ScheduledTaskTrigger -AtLogOn -User ([string]$a.User)
    $pri = New-ScheduledTaskPrincipal -UserId ([string]$a.User) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName ([string]$a.TaskName) -Action $act -Trigger $trg -Principal $pri -Force -ErrorAction Stop | Out-Null
}
$script:OsDefault['UnregisterTask'] = {
    param($a)
    Unregister-ScheduledTask -TaskName ([string]$a.Name) -Confirm:$false -ErrorAction Stop
}
$script:OsDefault['GetPrintJobs'] = {
    param($a)
    foreach ($j in @(Get-PrintJob -PrinterName ([string]$a.Queue) -ErrorAction SilentlyContinue)) {
        [pscustomobject]@{ Id = [int]$j.Id; JobStatus = [string]$j.JobStatus }
    }
}
$script:OsDefault['GetPrinterStatus'] = {
    param($a)
    $p = Get-Printer -Name ([string]$a.Name) -ErrorAction SilentlyContinue
    if ($null -eq $p) { return '' }
    return [string]$p.PrinterStatus
}
$script:OsDefault['PrintTestPage'] = {
    param($a)
    $q = ([string]$a.Queue).Replace("'", "''")
    $wp = Get-CimInstance -ClassName Win32_Printer -Filter ("Name='{0}'" -f $q.Replace('\', '\\')) -ErrorAction Stop
    if ($null -eq $wp) { throw 'queue not found for the test page' }
    $r = Invoke-CimMethod -InputObject $wp -MethodName PrintTestPage -ErrorAction Stop
    return [int]$r.ReturnValue
}
$script:OsDefault['GetScannerNames'] = {
    param($a)
    $names = @()
    try {
        $dm = New-Object -ComObject WIA.DeviceManager
        foreach ($di in $dm.DeviceInfos) {
            try { $names += [string]$di.Properties.Item('Name').Value } catch { }
        }
    } catch { }
    try {
        foreach ($d in @(Get-PnpDevice -Class Image -PresentOnly -ErrorAction SilentlyContinue)) { $names += [string]$d.FriendlyName }
    } catch { }
    foreach ($n in $names) { if ($n) { $n } }
}

function Set-PiOsOverride {
    # Tests: replace one or more command-layer actions. $Overrides = @{ ActionName = { param($a) ... } }
    param([Parameter(Mandatory = $true)][hashtable]$Overrides)
    foreach ($k in $Overrides.Keys) {
        if (-not $script:OsDefault.ContainsKey($k)) { throw "Unknown OS action: $k" }
        $script:OsOverride[$k] = $Overrides[$k]
    }
}

function Clear-PiOsOverride {
    $script:OsOverride = @{}
}

function Invoke-PiOs {
    # Runs one command-layer action with a hashtable of arguments. Emits whatever the action emits.
    param([Parameter(Mandatory = $true)][string]$Action, [hashtable]$With = @{})
    if (-not $script:OsDefault.ContainsKey($Action)) { throw "Unknown OS action: $Action" }
    if ($script:DryRunActive -and ($script:OsReadOnly -notcontains $Action)) {
        throw "Refusing to run '$Action' during a dry run."
    }
    $sb = $script:OsDefault[$Action]
    if ($script:OsOverride.ContainsKey($Action)) { $sb = $script:OsOverride[$Action] }
    & $sb $With
}

# ---------------------------------------------------------------------------------------------
# Small pure helpers
# ---------------------------------------------------------------------------------------------
function ConvertTo-PiIppHttpUrl {
    # ipp://host[:port]/path -> http://host:port/path (port 631 when absent); ipps -> https.
    param([Parameter(Mandatory = $true)][string]$Uri)
    $m = [regex]::Match($Uri, '^(?i)(ipps?)://([^/:]+)(?::(\d+))?(/.*)?$')
    if (-not $m.Success) { return $Uri }
    $scheme = 'http'; if ($m.Groups[1].Value -ieq 'ipps') { $scheme = 'https' }
    $port = '631'; if ($m.Groups[3].Success -and $m.Groups[3].Value) { $port = $m.Groups[3].Value }
    $path = '/'; if ($m.Groups[4].Success -and $m.Groups[4].Value) { $path = $m.Groups[4].Value }
    return ('{0}://{1}:{2}{3}' -f $scheme, $m.Groups[2].Value, $port, $path)
}

function Get-PiPublishedInfName {
    # First oemNN.inf token in pnputil's output (language independent), or ''.
    param([string]$Text)
    $m = [regex]::Match([string]$Text, '(?i)\boem\d+\.inf\b')
    if ($m.Success) { return $m.Value.ToLowerInvariant() }
    return ''
}

function Test-PiUsbNameMatch {
    # True when a USB device/queue name holds the model (letters and digits only, any case);
    # with no model, when it holds the vendor.
    param([string]$Name, [string]$Vendor, [string]$Model)
    $n = ([string]$Name) -replace '[^A-Za-z0-9]', ''
    $m = ([string]$Model) -replace '[^A-Za-z0-9]', ''
    $v = ([string]$Vendor) -replace '[^A-Za-z0-9]', ''
    if ($m) { return ($n.IndexOf($m, [StringComparison]::OrdinalIgnoreCase) -ge 0) }
    if ($v) { return ($n.IndexOf($v, [StringComparison]::OrdinalIgnoreCase) -ge 0) }
    return $false
}

function Test-PiCreatedQueue {
    # Did THIS run create a queue with this name (and not remove it again)?
    param([string]$RunRoot, [string]$Name)
    foreach ($i in @(Get-PiCreated -RunRoot $RunRoot)) {
        if ([string]$i.Kind -eq 'Queue' -and [string]$i.Name -ieq $Name) { return $true }
    }
    return $false
}

# ---------------------------------------------------------------------------------------------
# Step handlers. Each returns @{ Status = 'Done'|'Skipped'|'Warn'|'DryRun'|'NeedsInput'; Message }.
# ---------------------------------------------------------------------------------------------
function New-PiStepResult {
    param([string]$Kind, [string]$Status, [string]$Message = '')
    return [pscustomobject]@{ Kind = $Kind; Status = $Status; Message = $Message }
}

function Resolve-PiStepPath {
    param($Ctx, [string]$Relative)
    return (Join-Path $Ctx.BaseDir $Relative)
}

function Invoke-PiStepStageInf {
    param($Step, $Ctx)
    $inf = Resolve-PiStepPath $Ctx ([string]$Step.Inf)
    if (-not (Test-Path -LiteralPath $inf)) { throw "INF not found: $inf" }
    if ($Ctx.DryRun) { Write-PiLog 'Dry run: would install the driver files.' -Show; return (New-PiStepResult 'StageInf' 'DryRun') }
    $before = @(Invoke-PiOs 'GetDriverStoreNames')
    $r = Invoke-PiOs 'StageInf' @{ Inf = $inf }
    if ([int]$r.ExitCode -ne 0 -and [int]$r.ExitCode -ne 3010) { throw ("pnputil /add-driver failed (exit {0}): {1}" -f $r.ExitCode, ([string]$r.Output).Trim()) }
    $pub = Get-PiPublishedInfName ([string]$r.Output)
    if (-not $pub) {
        $after = @(Invoke-PiOs 'GetDriverStoreNames')
        $new = @($after | Where-Object { $before -notcontains $_ })
        if ($new.Count -gt 0) { $pub = [string]$new[0] }
    }
    if (-not $pub) { Write-PiLog 'pnputil gave no published name; nothing recorded for the driver store'; Write-PiLog 'The driver files were installed, but this tool cannot list them for removal later.' -Level Warn -Show; return (New-PiStepResult 'StageInf' 'Warn' 'no published name') }
    if ($before -contains $pub) {
        Write-PiLog ('driver package already in the driver store as {0}; left alone' -f $pub)
        Write-PiLog 'The driver files were already on this PC. They were left as they are.' -Show
        return (New-PiStepResult 'StageInf' 'Skipped' ('already staged as ' + $pub))
    }
    Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind DriverStore -Name $pub -Detail @{ Inf = [string]$Step.Inf } -Undo ('pnputil /delete-driver ' + $pub)
    Write-PiLog ('staged {0} as {1}' -f (Split-Path -Leaf $inf), $pub)
    Write-PiLog 'Driver files installed.' -Level Ok -Show
    return (New-PiStepResult 'StageInf' 'Done' $pub)
}

function Invoke-PiStepAddDriver {
    param($Step, $Ctx)
    $name = [string]$Step.Name
    $have = @(Invoke-PiOs 'GetDriverNames')
    if ($have -contains $name) { Write-PiLog ("printer driver '{0}' already installed; left alone" -f $name); Write-PiLog 'The printer driver was already installed. It was left as it is.' -Show; return (New-PiStepResult 'AddDriver' 'Skipped') }
    if ($Ctx.DryRun) { Write-PiLog 'Dry run: would add the printer driver.' -Show; return (New-PiStepResult 'AddDriver' 'DryRun') }
    Invoke-PiOs 'AddPrinterDriver' @{ Name = $name } | Out-Null
    $have = @(Invoke-PiOs 'GetDriverNames')
    if ($have -notcontains $name) { throw "Add-PrinterDriver did not produce a driver named '$name'" }
    Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind PrinterDriver -Name $name -Undo ('Remove-PrinterDriver -Name "' + $name + '"')
    Write-PiLog ("added printer driver '{0}'" -f $name)
    Write-PiLog 'Printer driver added.' -Level Ok -Show
    return (New-PiStepResult 'AddDriver' 'Done')
}

function Invoke-PiStepAddTcpIpPort {
    param($Step, $Ctx)
    $name = [string]$Step.Name
    $protocol = [string](Get-PiProp $Step 'Protocol' 'Raw')
    $portNumber = [int](Get-PiProp $Step 'PortNumber' 9100)
    $snmp = [bool](Get-PiProp $Step 'SnmpEnabled' $false)
    if (Invoke-PiOs 'GetPort' @{ Name = $name }) { Write-PiLog ('port {0} already exists; reused' -f $name); Write-PiLog 'The connection to the printer was already set up. It was reused.' -Show; return (New-PiStepResult 'AddTcpIpPort' 'Skipped') }
    if ($Ctx.DryRun) { Write-PiLog ('Dry run: would set up the connection to the printer at {0}.' -f $Step.Address) -Show; return (New-PiStepResult 'AddTcpIpPort' 'DryRun') }
    Invoke-PiOs 'AddTcpIpPort' @{ Name = $name; Address = [string]$Step.Address; PortNumber = $portNumber; Protocol = $protocol; LprQueue = [string](Get-PiProp $Step 'LprQueue' 'raw') } | Out-Null
    if (-not (Invoke-PiOs 'GetPort' @{ Name = $name })) { throw "port $name was not created" }
    Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind Port -Name $name -Detail @{ Address = [string]$Step.Address; Protocol = $protocol; PortNumber = $portNumber } -Undo ('Remove-PrinterPort -Name "' + $name + '"')
    $msg = ''
    if (-not $snmp) {
        try {
            $still = Invoke-PiOs 'SetPortSnmp' @{ Name = $name; Enabled = $false }
            if ($still) { $msg = 'could not turn SNMP status off'; Write-PiLog 'Could not turn off status polling (SNMP) on the printer connection. If the printer shows as offline, untick "SNMP Status Enabled" in the port settings.' -Level Warn -Show }
        } catch {
            $msg = 'could not check SNMP status: ' + $_.Exception.Message
            Write-PiLog $msg -Level Warn
            Write-PiLog 'Could not check the status polling (SNMP) setting on the printer connection. The printer should still work.' -Level Warn -Show
        }
    }
    Write-PiLog ('added port {0} ({1} {2}:{3})' -f $name, $protocol, $Step.Address, $portNumber)
    Write-PiLog ('Connection to the printer at {0} set up.' -f $Step.Address) -Level Ok -Show
    if ($msg) { return (New-PiStepResult 'AddTcpIpPort' 'Warn' $msg) }
    return (New-PiStepResult 'AddTcpIpPort' 'Done')
}

function Invoke-PiStepAddPrinter {
    param($Step, $Ctx)
    $name = [string]$Step.Name
    $ex = Invoke-PiOs 'GetPrinter' @{ Name = $name }
    if ($null -ne $ex) {
        if ([string]$ex.DriverName -eq [string]$Step.DriverName -and [string]$ex.PortName -eq [string]$Step.PortName) {
            Write-PiLog ("queue '{0}' already exists with the same driver and port; left alone" -f $name)
            Write-PiLog ('The printer "{0}" is already set up. It was left as it is.' -f $name) -Show
            return (New-PiStepResult 'AddPrinter' 'Skipped')
        }
        throw ("a queue named '{0}' already exists with a different driver or port ({1} / {2})" -f $name, $ex.DriverName, $ex.PortName)
    }
    if ($Ctx.DryRun) { Write-PiLog ('Dry run: would add the printer "{0}".' -f $name) -Show; return (New-PiStepResult 'AddPrinter' 'DryRun') }
    Invoke-PiOs 'AddPrinter' @{ Name = $name; DriverName = [string]$Step.DriverName; PortName = [string]$Step.PortName } | Out-Null
    if ($null -eq (Invoke-PiOs 'GetPrinter' @{ Name = $name })) { throw "queue '$name' was not created" }
    Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind Queue -Name $name -Detail @{ DriverName = [string]$Step.DriverName; PortName = [string]$Step.PortName } -Undo ('Remove-Printer -Name "' + $name + '"')
    Write-PiLog ("added queue '{0}'" -f $name)
    Write-PiLog ('Printer "{0}" added.' -f $name) -Level Ok -Show
    return (New-PiStepResult 'AddPrinter' 'Done')
}

function Invoke-PiStepAddIppPrinter {
    param($Step, $Ctx)
    $name = [string]$Step.Name
    if ($null -ne (Invoke-PiOs 'GetPrinter' @{ Name = $name })) { Write-PiLog ("queue '{0}' already exists; left alone" -f $name); Write-PiLog ('The printer "{0}" is already set up. It was left as it is.' -f $name) -Show; return (New-PiStepResult 'AddIppPrinter' 'Skipped') }
    if ($Ctx.DryRun) { Write-PiLog ('Dry run: would add the printer "{0}".' -f $name) -Show; return (New-PiStepResult 'AddIppPrinter' 'DryRun') }
    $drvBefore = @(Invoke-PiOs 'GetDriverNames')
    Invoke-PiOs 'AddIppPrinter' @{ Name = $name; Uri = [string]$Step.Uri } | Out-Null
    $q = Invoke-PiOs 'GetPrinter' @{ Name = $name }
    if ($null -eq $q) { throw "IPP queue '$name' was not created" }
    # The class driver and the IPP port Windows made are removed with the queue by Remove-Printer; a new
    # driver entry is recorded so undo can take it out when nothing else uses it.
    # Driver first, queue second: undo goes in reverse, so the queue is removed before its driver.
    $drvAfter = @(Invoke-PiOs 'GetDriverNames')
    foreach ($d in @($drvAfter | Where-Object { $drvBefore -notcontains $_ })) {
        Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind PrinterDriver -Name $d -Undo ('Remove-PrinterDriver -Name "' + $d + '"')
    }
    Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind Queue -Name $name -Detail @{ DriverName = [string]$q.DriverName; PortName = [string]$q.PortName; Uri = [string]$Step.Uri } -Undo ('Remove-Printer -Name "' + $name + '"')
    Write-PiLog ("added IPP queue '{0}' at {1}" -f $name, $Step.Uri)
    Write-PiLog ('Printer "{0}" added (Windows built-in driverless printing).' -f $name) -Level Ok -Show
    return (New-PiStepResult 'AddIppPrinter' 'Done')
}

function Invoke-PiStepAddConnection {
    # Shared queue for ALL users of this PC: install the server's driver as the elevated admin, drop the
    # per-admin connection again, then add a per-machine connection (printui /ga) and restart the spooler.
    param($Step, $Ctx)
    $path = [string]$Step.Path
    if (Invoke-PiOs 'GetMachineConnection' @{ Path = $path }) { Write-PiLog ('per-machine connection {0} already exists; left alone' -f $path); Write-PiLog 'This PC is already connected to the shared printer. It was left as it is.' -Show; return (New-PiStepResult 'AddConnection' 'Skipped') }
    if ($Ctx.DryRun) { Write-PiLog 'Dry run: would connect this PC to the shared printer.' -Show; return (New-PiStepResult 'AddConnection' 'DryRun') }
    $adminHad = ($null -ne (Invoke-PiOs 'GetPrinter' @{ Name = $path }))
    $drvBefore = @(Invoke-PiOs 'GetDriverNames')
    if (-not $adminHad) {
        Invoke-PiOs 'AddConnectionAsAdmin' @{ Path = $path } | Out-Null
        $drvAfter = @(Invoke-PiOs 'GetDriverNames')
        foreach ($d in @($drvAfter | Where-Object { $drvBefore -notcontains $_ })) {
            Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind PrinterDriver -Name $d -Undo ('Remove-PrinterDriver -Name "' + $d + '"')
        }
        # Only this run's own admin connection is removed again.
        Invoke-PiOs 'RemovePrinter' @{ Name = $path } | Out-Null
    }
    $rc = Invoke-PiOs 'PrintUiGa' @{ Path = $path }
    Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind Connection -Name $path -Undo ('rundll32 printui.dll,PrintUIEntry /gd /n"' + $path + '"')
    Invoke-PiOs 'RestartSpooler' | Out-Null
    $seen = $false
    for ($i = 0; $i -lt 5; $i++) {
        if (Invoke-PiOs 'GetMachineConnection' @{ Path = $path }) { $seen = $true; break }
        Invoke-PiOs 'Sleep' @{ Seconds = 2 } | Out-Null
    }
    if (-not $seen) {
        Write-PiLog ('per-machine connection {0} was added (printui exit {1}) but could not be confirmed in the registry' -f $path, $rc)
        Write-PiLog 'The shared printer was added, but Windows has not confirmed it yet. It shows for each user the next time they sign in.' -Level Warn -Show
        return (New-PiStepResult 'AddConnection' 'Warn' 'not confirmed')
    }
    Write-PiLog ('added per-machine connection {0}' -f $path)
    Write-PiLog 'Connected to the shared printer. It shows for every user the next time they sign in.' -Level Ok -Show
    return (New-PiStepResult 'AddConnection' 'Done')
}

function Invoke-PiStepRunInstaller {
    param($Step, $Ctx)
    $file = Resolve-PiStepPath $Ctx ([string]$Step.File)
    if (-not (Test-Path -LiteralPath $file)) { throw "installer not found: $file" }
    $interactive = [bool](Get-PiProp $Step 'Interactive' $false)
    $argText = [string](Get-PiProp $Step 'Args' '')
    $exe = $file; $argList = $argText
    if ([IO.Path]::GetExtension($file) -ieq '.msi') {
        $exe = 'msiexec.exe'
        $extra = $argText
        if (-not $extra -and -not $interactive) { $extra = '/qn /norestart' }
        $argList = ('/i "{0}" {1}' -f $file, $extra).Trim()
    }
    if ($Ctx.DryRun) { Write-PiLog ('Dry run: would run the manufacturer''s installer ({0}).' -f (Split-Path -Leaf $file)) -Show; return (New-PiStepResult 'RunInstaller' 'DryRun') }
    if ($interactive) { Write-PiLog 'The manufacturer''s installer opens its own window. Finish it there; this tool waits.' -Show }
    Write-PiLog ('running {0} {1}' -f $exe, $argList)
    $before = @(Invoke-PiOs 'GetUninstallEntries')
    $rc = [int](Invoke-PiOs 'RunProcess' @{ File = $exe; Args = $argList; Interactive = $interactive })
    if ($rc -ne 0 -and $rc -ne 3010 -and $rc -ne 1641) { throw ("installer {0} ended with exit code {1}" -f (Split-Path -Leaf $file), $rc) }
    $beforeKeys = @($before | ForEach-Object { [string]$_.Key })
    $new = @(Invoke-PiOs 'GetUninstallEntries' | Where-Object { $beforeKeys -notcontains [string]$_.Key })
    foreach ($n in $new) {
        Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind Software -Name ([string]$n.DisplayName) -Detail @{ UninstallString = [string]$n.UninstallString; Key = [string]$n.Key; File = [string]$Step.File } -Undo ([string]$n.UninstallString)
    }
    if ($new.Count -eq 0) {
        Write-PiLog 'The installer finished, but it did not add anything to the list of installed programs. If this try has to be undone, remove its software by hand (it may also have been installed already).' -Level Warn -Show
        return (New-PiStepResult 'RunInstaller' 'Warn' 'no uninstall entry found')
    }
    $m = ''; if ($rc -eq 3010 -or $rc -eq 1641) { $m = 'restart required' }
    Write-PiLog ('installer {0} finished ({1} new program entries)' -f (Split-Path -Leaf $file), $new.Count)
    Write-PiLog 'The manufacturer''s installer finished.' -Level Ok -Show
    return (New-PiStepResult 'RunInstaller' 'Done' $m)
}

function Invoke-PiStepWaitUsbDevice {
    param($Step, $Ctx)
    $vendor = [string](Get-PiProp $Step 'Vendor' ''); $model = [string](Get-PiProp $Step 'Model' '')
    $timeout = [int](Get-PiProp $Step 'TimeoutSec' 600)
    $queueName = [string](Get-PiProp $Step 'QueueName' '')
    $driverName = [string](Get-PiProp $Step 'DriverName' '')
    if ($Ctx.DryRun) { Write-PiLog 'Dry run: would wait for the USB printer.' -Show; return (New-PiStepResult 'WaitUsbDevice' 'DryRun') }
    $queuesBefore = @(Invoke-PiOs 'GetUsbQueues' | ForEach-Object { [string]$_.Name })
    $found = $false
    $present = @(Invoke-PiOs 'GetUsbPrintDevices' | Where-Object { Test-PiUsbNameMatch ([string]$_.Name) $vendor $model })
    if ($present.Count -gt 0) { $found = $true }
    if (-not $found) {
        $a = Invoke-PiOs 'Ask' @{ Question = "Plug in the printer's USB cable and turn the printer on, then press Enter (S to stop): " }
        if ($a -ieq 'S') { return (New-PiStepResult 'WaitUsbDevice' 'NeedsInput' 'stopped at the USB prompt') }
        $waited = 0
        while ($waited -le $timeout) {
            $present = @(Invoke-PiOs 'GetUsbPrintDevices' | Where-Object { Test-PiUsbNameMatch ([string]$_.Name) $vendor $model })
            if ($present.Count -gt 0) { $found = $true; break }
            Invoke-PiOs 'Sleep' @{ Seconds = 3 } | Out-Null
            $waited += 3
        }
    }
    if (-not $found) { throw ("no USB printer matching '{0} {1}' appeared within {2} seconds" -f $vendor, $model, $timeout) }
    Write-PiLog 'The USB printer was found. Waiting for Windows to set it up...' -Show
    # Plug and Play usually creates the queue by itself (the driver is already staged).
    $queue = $null
    for ($i = 0; $i -lt 30; $i++) {
        $qs = @(Invoke-PiOs 'GetUsbQueues' | Where-Object { Test-PiUsbNameMatch ([string]$_.Name + ' ' + [string]$_.DriverName) $vendor $model })
        $newQ = @($qs | Where-Object { $queuesBefore -notcontains [string]$_.Name })
        if ($newQ.Count -gt 0) { $queue = $newQ[0]; break }
        Invoke-PiOs 'Sleep' @{ Seconds = 3 } | Out-Null
    }
    if ($null -ne $queue) {
        $final = [string]$queue.Name
        if ($queueName -and $final -ne $queueName) {
            if ($null -eq (Invoke-PiOs 'GetPrinter' @{ Name = $queueName })) {
                try { Invoke-PiOs 'RenamePrinter' @{ Name = $final; NewName = $queueName } | Out-Null; $final = $queueName }
                catch {
                    Write-PiLog ("could not rename the queue to '{0}': {1}" -f $queueName, $_.Exception.Message) -Level Warn
                    Write-PiLog ('The printer could not be renamed to "{0}". It keeps the name Windows gave it.' -f $queueName) -Level Warn -Show
                }
            }
        }
        Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind Queue -Name $final -Detail @{ DriverName = [string]$queue.DriverName; PortName = [string]$queue.PortName; By = 'PlugAndPlay' } -Undo ('Remove-Printer -Name "' + $final + '"')
        Write-PiLog ("Windows created the queue '{0}'" -f $final)
        Write-PiLog ('Windows set up the printer "{0}".' -f $final) -Level Ok -Show
        return (New-PiStepResult 'WaitUsbDevice' 'Done' $final)
    }
    # Windows did not make a queue: build one on the USB port with the staged driver.
    if (-not $driverName) { throw 'Windows did not create a queue for the USB printer and no driver name is known' }
    $name = $queueName; if (-not $name) { $name = ($vendor + ' ' + $model).Trim() }
    $used = @(Invoke-PiOs 'GetPrinters' | ForEach-Object { [string]$_.PortName })
    $port = @(Invoke-PiOs 'GetUsbPorts' | Where-Object { $used -notcontains [string]$_ } | Select-Object -First 1)
    if ($port.Count -eq 0) { throw 'no free USB printer port was found' }
    Invoke-PiOs 'AddPrinter' @{ Name = $name; DriverName = $driverName; PortName = [string]$port[0] } | Out-Null
    Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind Queue -Name $name -Detail @{ DriverName = $driverName; PortName = [string]$port[0]; By = 'Tool' } -Undo ('Remove-Printer -Name "' + $name + '"')
    Write-PiLog ("added queue '{0}' on {1}" -f $name, $port[0])
    Write-PiLog ('Printer "{0}" added on the USB connection.' -f $name) -Level Ok -Show
    return (New-PiStepResult 'WaitUsbDevice' 'Done' $name)
}

function Invoke-PiStepConfigure {
    param($Step, $Ctx)
    $queue = [string]$Step.Queue
    $paper = [string](Get-PiProp $Step 'PaperSize' '')
    $duplex = [string](Get-PiProp $Step 'Duplex' '')
    if ($queue.StartsWith('\\')) {
        Write-PiLog ("'{0}' is a shared queue; paper size and duplex belong to the print server" -f $queue)
        Write-PiLog 'This printer is shared from a print server, which keeps its own paper and two-sided settings. Nothing was changed here.' -Show
        return (New-PiStepResult 'Configure' 'Skipped' 'shared queue')
    }
    if (-not $paper -and -not $duplex) { return (New-PiStepResult 'Configure' 'Skipped' 'nothing to set') }
    if ($Ctx.DryRun) { Write-PiLog 'Dry run: would set the paper size and two-sided printing.' -Show; return (New-PiStepResult 'Configure' 'DryRun') }
    if ($null -eq (Invoke-PiOs 'GetPrinter' @{ Name = $queue })) { throw "queue '$queue' not found for Configure" }
    $before = $null
    try { $before = Invoke-PiOs 'GetPrintConfiguration' @{ Queue = $queue } } catch { }
    try {
        Invoke-PiOs 'SetPrintConfiguration' @{ Queue = $queue; PaperSize = $paper; DuplexingMode = $duplex } | Out-Null
    } catch {
        # A driver that does not offer the setting is not a reason to throw the install away.
        Write-PiLog ("could not set the print defaults on '{0}': {1}" -f $queue, $_.Exception.Message) -Level Warn
        Write-PiLog 'The driver did not accept the paper size or two-sided settings. The printer still works; change them by hand if needed.' -Level Warn -Show
        return (New-PiStepResult 'Configure' 'Warn' $_.Exception.Message)
    }
    if ($null -ne $before -and -not (Test-PiCreatedQueue -RunRoot $Ctx.RunRoot -Name $queue)) {
        # Only a queue that was there before this run needs its old settings remembered.
        Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind Setting -Name ('PrintConfiguration ' + $queue) -Detail @{ Action = 'PrintConfiguration'; Queue = $queue; Before = @{ PaperSize = [string]$before.PaperSize; DuplexingMode = [string]$before.DuplexingMode } } -Undo 'Set-PrintConfiguration (previous values)'
    }
    Write-PiLog ("print defaults set on '{0}' (paper '{1}', duplex '{2}')" -f $queue, $paper, $duplex)
    if ($paper) { Write-PiLog ('Paper size set to {0}.' -f $paper) -Level Ok -Show } else { Write-PiLog 'Printer settings applied.' -Level Ok -Show }
    return (New-PiStepResult 'Configure' 'Done')
}

function New-PiDefaultPrinterScript {
    # PowerShell text that makes $Queue the default printer of whoever runs it; with $DeleteTask the task
    # deletes itself afterwards (the logon-time variant).
    param([Parameter(Mandatory = $true)][string]$Queue, [string]$DeleteTask = '')
    $q = $Queue.Replace("'", "''")
    $s = "try { (New-Object -ComObject WScript.Network).SetDefaultPrinter('$q'); `$ok = 0 } catch { `$ok = 1 }; "
    if ($DeleteTask) { $s += ("if (`$ok -eq 0) {{ schtasks.exe /delete /tn '{0}' /f | Out-Null }}; " -f $DeleteTask.Replace("'", "''")) }
    $s += 'exit $ok'
    return $s
}

function Invoke-PiStepUserDefault {
    # The default printer belongs to the SIGNED-IN user, not the elevated admin running this tool.
    param($Step, $Ctx)
    $queue = [string]$Step.Queue
    if (-not [bool](Get-PiProp $Step 'SetDefault' $true)) { return (New-PiStepResult 'UserDefault' 'Skipped') }
    $user = [string](Invoke-PiOs 'GetSignedInUser')
    $stamp = Get-Date -Format 'yyyyMMddHHmmss'
    if ($Ctx.DryRun) { Write-PiLog 'Dry run: would make this the default printer.' -Show; return (New-PiStepResult 'UserDefault' 'DryRun') }
    if ($user) {
        $task = 'RIT-PrinterInstaller-Default-' + $stamp
        $r = Invoke-PiOs 'RunUserTask' @{ User = $user; TaskName = $task; Script = (New-PiDefaultPrinterScript -Queue $queue) }
        if ($r.Ok) {
            Write-PiLog ("'{0}' is now the default printer of {1}" -f $queue, $user)
            Write-PiLog ('"{0}" is now the default printer for {1}.' -f $queue, $user) -Level Ok -Show
            return (New-PiStepResult 'UserDefault' 'Done' $user)
        }
        Write-PiLog ('could not set the default printer for {0} now ({1})' -f $user, $r.Message)
        Write-PiLog ('Could not make it the default printer for {0} right now. It will be set the next time they sign in.' -f $user) -Level Warn -Show
    } else {
        $user = [string](Invoke-PiOs 'GetLastLoggedOnUser')
        if (-not $user) {
            Write-PiLog 'Nobody is signed in and no earlier user is known. Set the default printer by hand.' -Level Warn -Show
            return (New-PiStepResult 'UserDefault' 'Warn' 'no user')
        }
        Write-PiLog ('Nobody is signed in. It will become the default printer for {0} the next time they sign in.' -f $user) -Show
    }
    $task = 'RIT-PrinterInstaller-DefaultAtLogon-' + $stamp
    Invoke-PiOs 'RegisterLogonTask' @{ User = $user; TaskName = $task; Script = (New-PiDefaultPrinterScript -Queue $queue -DeleteTask $task) } | Out-Null
    Add-PiCreated -RunRoot $Ctx.RunRoot -Attempt $Ctx.Attempt -Kind UserTask -Name $task -Detail @{ User = $user; Queue = $queue } -Undo ('Unregister-ScheduledTask -TaskName ' + $task)
    return (New-PiStepResult 'UserDefault' 'Warn' ('default printer will be set at the next sign-in of ' + $user))
}

# ---------------------------------------------------------------------------------------------
# The executor
# ---------------------------------------------------------------------------------------------
function Get-PiStepProgressText {
    # The line printed when a step starts, in words (empty = nothing to say; the step asks its own question).
    param([string]$Kind, $Step)
    switch ($Kind) {
        'StageInf' { return 'Installing the driver files...' }
        'AddDriver' { return 'Adding the printer driver to Windows...' }
        'AddTcpIpPort' { return 'Setting up the connection to the printer...' }
        'AddPrinter' { return ('Adding the printer "{0}"...' -f (Get-PiProp $Step 'Name' '')) }
        'AddIppPrinter' { return ('Adding the printer "{0}"...' -f (Get-PiProp $Step 'Name' '')) }
        'AddConnection' { return 'Connecting this PC to the shared printer...' }
        'RunInstaller' { return "Running the manufacturer's installer..." }
        'Configure' { return 'Applying the paper size and printer settings...' }
        'UserDefault' { return 'Making it the default printer...' }
    }
    return ''
}

function Get-PiStepFailText {
    # What to tell the technician when a step fails (the exception text goes to the log only).
    param([string]$Kind)
    switch ($Kind) {
        'StageInf' { return 'Windows did not accept the driver files. The driver may not suit this PC.' }
        'AddDriver' { return 'Windows could not add the printer driver.' }
        'AddTcpIpPort' { return 'Could not set up the connection to the printer.' }
        'AddPrinter' { return 'Could not add the printer. A printer with this name may already exist with other settings.' }
        'AddIppPrinter' { return 'Could not add the printer through driverless printing. Check that the printer is on and reachable.' }
        'AddConnection' { return 'Could not connect to the shared printer. Check the print server name and that this PC can reach it.' }
        'RunInstaller' { return "The manufacturer's installer did not finish properly." }
        'WaitUsbDevice' { return 'The USB printer did not show up. Check the cable and that the printer is switched on.' }
        'Configure' { return 'Could not apply the printer settings.' }
        'UserDefault' { return 'Could not set the default printer.' }
    }
    return 'A step of the install failed.'
}

function Invoke-PiRecipeSteps {
    # Runs Steps in order. Stops at the first failing step. Returns
    # @{ Status = 'Ok'|'Failed'|'NeedsInput'; FailedStep; Message; Results[] }.
    param([Parameter(Mandatory = $true)]$Steps,
          [Parameter(Mandatory = $true)][string]$BaseDir,
          [Parameter(Mandatory = $true)][string]$RunRoot,
          [Parameter(Mandatory = $true)][int]$Attempt,
          [switch]$DryRun)
    $ctx = [pscustomobject]@{ BaseDir = $BaseDir; RunRoot = $RunRoot; Attempt = $Attempt; DryRun = [bool]$DryRun }
    $script:DryRunActive = [bool]$DryRun
    $results = @()
    try {
        $idx = 0
        foreach ($step in @(ConvertTo-PiArray $Steps)) {
            if ($step -is [System.Collections.IDictionary]) { $step = [pscustomobject]$step }
            $kind = [string](Get-PiProp $step 'Kind' '')
            Write-PiLog ('step {0}: {1}' -f $idx, $kind)
            $progress = Get-PiStepProgressText $kind $step
            if ($progress) { Write-PiLog $progress -Show }
            $res = $null
            try {
                switch ($kind) {
                    'StageInf'      { $res = Invoke-PiStepStageInf $step $ctx }
                    'AddDriver'     { $res = Invoke-PiStepAddDriver $step $ctx }
                    'AddTcpIpPort'  { $res = Invoke-PiStepAddTcpIpPort $step $ctx }
                    'AddIppPrinter' { $res = Invoke-PiStepAddIppPrinter $step $ctx }
                    'AddPrinter'    { $res = Invoke-PiStepAddPrinter $step $ctx }
                    'AddConnection' { $res = Invoke-PiStepAddConnection $step $ctx }
                    'RunInstaller'  { $res = Invoke-PiStepRunInstaller $step $ctx }
                    'WaitUsbDevice' { $res = Invoke-PiStepWaitUsbDevice $step $ctx }
                    'Configure'     { $res = Invoke-PiStepConfigure $step $ctx }
                    'UserDefault'   { $res = Invoke-PiStepUserDefault $step $ctx }
                    default         { throw "Unknown step kind: '$kind'" }
                }
            } catch {
                Write-PiLog ('step {0} ({1}) failed: {2}' -f $idx, $kind, $_.Exception.Message) -Level Error
                Write-PiLog (Get-PiStepFailText $kind) -Level Error -Show
                $results += (New-PiStepResult $kind 'Failed' $_.Exception.Message)
                return [pscustomobject]@{ Status = 'Failed'; FailedStep = $idx; Message = ('{0}: {1}' -f $kind, $_.Exception.Message); Results = $results }
            }
            $results += $res
            if ($res.Status -eq 'NeedsInput') {
                return [pscustomobject]@{ Status = 'NeedsInput'; FailedStep = $idx; Message = $res.Message; Results = $results }
            }
            $idx++
        }
    } finally {
        $script:DryRunActive = $false
    }
    return [pscustomobject]@{ Status = 'Ok'; FailedStep = -1; Message = ''; Results = $results }
}

Export-ModuleMember -Function Invoke-PiRecipeSteps, Invoke-PiOs, Set-PiOsOverride, Clear-PiOsOverride,
    ConvertTo-PiIppHttpUrl, Get-PiPublishedInfName, Test-PiUsbNameMatch, Test-PiCreatedQueue, New-PiDefaultPrinterScript
