# Install.Helpers.psm1 - logic for stages 5-9, Undo and Apply-Recipe, kept apart from the scripts so it can
# be tested with fixture files and the Recipe.psm1 command layer. PowerShell 5.1, pure ASCII, no BOM.
Set-StrictMode -Version 2.0

Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Recipe.psm1') -DisableNameChecking

# ---------------------------------------------------------------------------------------------
# Plan / option lookups
# ---------------------------------------------------------------------------------------------
function Get-PiPlanOption {
    param($Plan, [string]$Id)
    if (-not $Id) { return $null }
    foreach ($o in @(ConvertTo-PiArray (Get-PiProp $Plan 'Options'))) {
        if ([string](Get-PiProp $o 'Id' '') -ieq $Id) { return $o }
    }
    return $null
}

function Get-PiPlanAttempt {
    param($Plan, [int]$Index)
    foreach ($a in @(ConvertTo-PiArray (Get-PiProp $Plan 'Attempts'))) {
        if ([int](Get-PiProp $a 'Index' -1) -eq $Index) { return $a }
    }
    return $null
}

function Get-PiGetOptionEntry {
    # The entry for one option in get-attempt-<n>.json.
    param($Get, [string]$Id)
    foreach ($e in @(ConvertTo-PiArray (Get-PiProp $Get 'Options'))) {
        if ([string](Get-PiProp $e 'OptionId' '') -ieq $Id) { return $e }
    }
    return $null
}

function Get-PiArchitectureName {
    $a = $env:PROCESSOR_ARCHITEW6432
    if (-not $a) { $a = $env:PROCESSOR_ARCHITECTURE }
    switch -Regex ([string]$a) {
        '^(?i)ARM64$' { return 'ARM64' }
        '^(?i)(AMD64|x64)$' { return 'x64' }
        default { return 'x86' }
    }
}

function Get-PiProtectedPrintMode {
    # Windows protected print mode (WPP). Read defensively: policy first, then the live setting.
    # Same values 2-Identify.ps1 reads for pc.json.
    $paths = @(
        @{ Key = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Printers\WPP'; Name = 'WindowsProtectedPrintGroupPolicyState' },
        @{ Key = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Printers\WPP'; Name = 'WindowsProtectedPrintMode' },
        @{ Key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print\WPP'; Name = 'WindowsProtectedPrintMode' }
    )
    foreach ($p in $paths) {
        try {
            $v = (Get-ItemProperty -LiteralPath $p.Key -Name $p.Name -ErrorAction Stop).($p.Name)
            if ([int]$v -eq 1) { return $true }
        } catch { }
    }
    return $false
}

function Get-PiFreeQueueName {
    param([Parameter(Mandatory = $true)][string]$Base, [string[]]$Taken = @())
    if ($Taken -notcontains $Base) { return $Base }
    $i = 2
    while ($Taken -contains ('{0} ({1})' -f $Base, $i)) { $i++ }
    return ('{0} ({1})' -f $Base, $i)
}

# ---------------------------------------------------------------------------------------------
# Existing queue handling (6-Install)
# ---------------------------------------------------------------------------------------------
function Find-PiExistingQueues {
    # Queues in pc.json that already belong to this printer.
    param($Pc, $Device, $Plan)
    $addr = [string](Get-PiProp $Device 'Address' (Get-PiProp (Get-PiProp $Plan 'Printer') 'Address' ''))
    $share = [string](Get-PiProp $Device 'SharePath' (Get-PiProp (Get-PiProp $Plan 'Printer') 'SharePath' ''))
    $conn = [string](Get-PiProp $Device 'Connection' (Get-PiProp (Get-PiProp $Plan 'Printer') 'Connection' 'Network'))
    $vendor = [string](Get-PiProp (Get-PiProp $Plan 'Printer') 'Vendor' '')
    $model = [string](Get-PiProp (Get-PiProp $Plan 'Printer') 'Model' (Get-PiProp $Device 'Model' ''))
    foreach ($q in @(ConvertTo-PiArray (Get-PiProp $Pc 'ExistingQueues'))) {
        $name = [string](Get-PiProp $q 'Name' '')
        $hit = $false
        if ($conn -eq 'Network' -and $addr) {
            if ([string](Get-PiProp $q 'HostAddress' '') -eq $addr) { $hit = $true }
            elseif (([string](Get-PiProp $q 'PortName' '')).IndexOf($addr, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $hit = $true }
        } elseif ($conn -eq 'Shared' -and $share) {
            if ($name -ieq $share) { $hit = $true }
        } elseif ($conn -eq 'Usb') {
            if ([string](Get-PiProp $q 'PortType' '') -eq 'Usb' -and (Test-PiUsbNameMatch $name $vendor $model)) { $hit = $true }
        }
        if ($hit) { $q }
    }
}

function Resolve-PiQueueDecision {
    # Decides the queue name, asking ExistingQueue / ConfirmReplace when the printer already has a queue.
    # Returns @{ Status = 'Ok'|'NeedsInput'; QueueName; Decision = 'None'|'Keep'|'Replace' }.
    param([Parameter(Mandatory = $true)][string]$RunRoot, [Parameter(Mandatory = $true)][int]$Attempt,
          $Plan, $Device, $Pc)
    $base = [string](Get-PiProp $Plan 'QueueName' '')
    $conn = [string](Get-PiProp $Device 'Connection' (Get-PiProp (Get-PiProp $Plan 'Printer') 'Connection' 'Network'))
    $existing = @(Find-PiExistingQueues -Pc $Pc -Device $Device -Plan $Plan)
    $file = Join-Path $RunRoot 'existing-queue.json'
    $stored = Read-PiJson -Path $file
    $taken = @()
    foreach ($q in @(ConvertTo-PiArray (Get-PiProp $Pc 'ExistingQueues'))) { $taken += [string](Get-PiProp $q 'Name' '') }
    foreach ($q in @(Invoke-PiOs 'GetPrinters')) { $taken += [string]$q.Name }

    if ($conn -eq 'Shared') {
        # The connection IS the queue; a queue with that name is the same connection, not a second copy.
        return [pscustomobject]@{ Status = 'Ok'; QueueName = $base; Decision = 'None' }
    }
    if ($existing.Count -eq 0) {
        return [pscustomobject]@{ Status = 'Ok'; QueueName = (Get-PiFreeQueueName $base $taken); Decision = 'None' }
    }
    $decision = ''
    if ($null -ne $stored) { $decision = [string](Get-PiProp $stored 'Decision' '') }
    if (-not $decision) {
        Write-PiLog 'This printer is already installed on this PC as:' -Show
        foreach ($q in $existing) {
            Write-PiLog ('existing queue {0} (driver {1}, port {2})' -f (Get-PiProp $q 'Name' ''), (Get-PiProp $q 'DriverName' ''), (Get-PiProp $q 'PortName' ''))
            Write-PiLog ('  ' + (Get-PiProp $q 'Name' '')) -Show
        }
        $a = Read-PiAnswerVia 'A printer for this device is already installed. Keep it and add the new one, or replace it? [K/r/s] '
        if ($a -ieq 'S') { return [pscustomobject]@{ Status = 'NeedsInput'; QueueName = $base; Decision = 'None' } }
        $decision = 'Keep'
        if ($a -ieq 'R') {
            $c = Read-PiAnswerVia 'Type REPLACE to remove the existing printer and install the new one: '
            if ($c -ceq 'REPLACE') { $decision = 'Replace' } else { Write-PiLog 'You did not type REPLACE, so the existing printer stays and the new one is added next to it.' -Show }
        }
        Write-PiJson -Path $file -Object ([pscustomobject]@{ SchemaVersion = 1; Decision = $decision; Queues = @($existing | ForEach-Object { [string]$_.Name }) })
    }
    if ($decision -eq 'Replace') {
        foreach ($q in $existing) {
            $name = [string](Get-PiProp $q 'Name' '')
            if ($null -eq (Invoke-PiOs 'GetPrinter' @{ Name = $name })) { continue }
            Invoke-PiOs 'RemovePrinter' @{ Name = $name } | Out-Null
            Add-PiCreated -RunRoot $RunRoot -Attempt $Attempt -Kind Setting -Name ('Replaced queue ' + $name) `
                -Detail @{ Action = 'ReplacedQueue'; Before = @{ Name = $name; DriverName = [string](Get-PiProp $q 'DriverName' ''); PortName = [string](Get-PiProp $q 'PortName' '') } } `
                -Undo ('recreate queue "' + $name + '"')
            Write-PiLog ('Removed the old printer "{0}", as you asked.' -f $name) -Level Ok -Show
            $taken = @($taken | Where-Object { $_ -ine $name })
        }
        return [pscustomobject]@{ Status = 'Ok'; QueueName = (Get-PiFreeQueueName $base $taken); Decision = 'Replace' }
    }
    return [pscustomobject]@{ Status = 'Ok'; QueueName = (Get-PiFreeQueueName $base $taken); Decision = 'Keep' }
}

function Read-PiAnswerVia {
    # Every engine question goes through the command layer's Ask (default: Read-PiAnswer).
    param([string]$Question)
    return [string](Invoke-PiOs 'Ask' @{ Question = $Question })
}

# ---------------------------------------------------------------------------------------------
# Step building (6-Install)
# ---------------------------------------------------------------------------------------------
function Get-PiPortChoice {
    # Raw 9100 unless it is closed and LPR 515 is open.
    param($Device)
    $open = Get-PiProp $Device 'PortsOpen'
    $p9100 = $true; $p515 = $false
    if ($null -ne $open) {
        $v = Get-PiProp $open '9100' $null; if ($null -ne $v) { $p9100 = [bool]$v }
        $v = Get-PiProp $open '515' $null; if ($null -ne $v) { $p515 = [bool]$v }
    }
    if (-not $p9100 -and $p515) { return @{ Protocol = 'Lpr'; PortNumber = 515 } }
    return @{ Protocol = 'Raw'; PortNumber = 9100 }
}

function New-PiInstallSteps {
    # Pure: plan + get-attempt + device + pc -> steps. Returns @{ Steps; Queue; Requirements; Notes }.
    param([Parameter(Mandatory = $true)]$Plan, [Parameter(Mandatory = $true)][int]$Attempt,
          [Parameter(Mandatory = $true)]$Get, $Device, $Pc, [Parameter(Mandatory = $true)][string]$QueueName)
    $att = Get-PiPlanAttempt $Plan $Attempt
    if ($null -eq $att) { throw "plan.json has no attempt $Attempt" }
    $printId = [string](Get-PiProp $att 'Print' ''); $scanId = [string](Get-PiProp $att 'Scan' '')
    $po = Get-PiPlanOption $Plan $printId
    if ($null -eq $po) { throw "plan.json has no option '$printId'" }
    $pe = Get-PiGetOptionEntry $Get $printId
    $pp = Get-PiProp $Plan 'Printer'
    $conn = [string](Get-PiProp $Device 'Connection' (Get-PiProp $pp 'Connection' 'Network'))
    $addr = [string](Get-PiProp $Device 'Address' (Get-PiProp $pp 'Address' ''))
    $vendor = [string](Get-PiProp $pp 'Vendor' (Get-PiProp $Device 'Vendor' ''))
    $model = [string](Get-PiProp $pp 'Model' (Get-PiProp $Device 'Model' ''))
    $method = [string](Get-PiProp $po 'Method' '')
    $pkg = Get-PiProp $po 'Package'
    $itype = [string](Get-PiProp $pkg 'InstallerType' 'None')
    $steps = @(); $notes = @(); $queue = $QueueName; $needsReach = ''; $interactive = $false
    $driverName = [string](Get-PiProp $pkg 'DriverName' '')
    if ($null -ne $pe -and [string](Get-PiProp $pe 'DriverName' '')) { $driverName = [string](Get-PiProp $pe 'DriverName' '') }

    $installerStep = {
        param($entry, $package)
        $silent = [bool](Get-PiProp $package 'Silent' $true)
        $f = [string](Get-PiProp $entry 'File' '')
        if (-not $f) { throw 'the package has no installer file' }
        return [pscustomobject][ordered]@{ Kind = 'RunInstaller'; File = $f; Args = [string](Get-PiProp $package 'SilentArgs' ''); Interactive = (-not $silent) }
    }

    # ----- print track -----
    if ($conn -eq 'Shared' -or $method -eq 'SharedQueue') {
        $path = [string](Get-PiProp $pp 'SharePath' (Get-PiProp $Device 'SharePath' ''))
        if (-not $path) { $sq = @(ConvertTo-PiArray (Get-PiProp $Device 'SharedQueues')); if ($sq.Count -gt 0) { $path = [string]$sq[0] } }
        if (-not $path) { throw 'shared queue: no \\server\queue path in the plan or device' }
        $steps += [pscustomobject][ordered]@{ Kind = 'AddConnection'; Path = $path }
        $queue = $path
        $m = [regex]::Match($path, '^\\\\([^\\]+)\\'); if ($m.Success) { $needsReach = $m.Groups[1].Value }
    } elseif ($method -eq 'Ipp') {
        if ($conn -ne 'Network') { throw 'IPP needs a network printer' }
        $uri = [string](Get-PiProp (Get-PiProp $Device 'Ipp') 'Uri' '')
        if (-not $uri) { $uri = 'ipp://' + $addr + '/ipp/print' }
        $steps += [pscustomobject][ordered]@{ Kind = 'AddIppPrinter'; Name = $queue; Uri = $uri }
        $needsReach = $addr
    } else {
        $isSuite = ($method -eq 'VendorSuite')
        if ($itype -eq 'Inf' -or $itype -eq 'Zip') {
            $inf = ''; if ($null -ne $pe) { $inf = [string](Get-PiProp $pe 'PrintInf' '') }
            if (-not $inf) { throw "no printer INF was found for option '$printId'" }
            $steps += [pscustomobject][ordered]@{ Kind = 'StageInf'; Inf = $inf }
        } elseif ($itype -eq 'Exe' -or $itype -eq 'Msi') {
            if ($null -eq $pe) { throw "no get result for option '$printId'" }
            $st = & $installerStep $pe $pkg
            if ($st.Interactive) { $interactive = $true }
            $steps += $st
        } elseif ($itype -eq 'StoreApp') {
            throw 'Store apps are not installed by this tool'
        }
        if ($conn -eq 'Usb') {
            if ($driverName -and ($itype -eq 'Inf' -or $itype -eq 'Zip' -or $itype -eq 'None')) { $steps += [pscustomobject][ordered]@{ Kind = 'AddDriver'; Name = $driverName } }
            $steps += [pscustomobject][ordered]@{ Kind = 'WaitUsbDevice'; Vendor = $vendor; Model = $model; TimeoutSec = 600; QueueName = $queue; DriverName = $driverName }
        } else {
            if (-not $addr) { throw 'network printer without an address' }
            $needsReach = $addr
            if ($driverName) {
                $portChoice = Get-PiPortChoice $Device
                if ($itype -ne 'Exe' -and $itype -ne 'Msi') { $steps += [pscustomobject][ordered]@{ Kind = 'AddDriver'; Name = $driverName } }
                if ($portChoice.Protocol -eq 'Lpr') {
                    $portName = 'LPR_' + $addr
                    $steps += [pscustomobject][ordered]@{ Kind = 'AddTcpIpPort'; Name = $portName; Address = $addr; Protocol = 'Lpr'; PortNumber = 515; LprQueue = 'lp'; SnmpEnabled = $false }
                } else {
                    $portName = 'IP_' + $addr
                    $steps += [pscustomobject][ordered]@{ Kind = 'AddTcpIpPort'; Name = $portName; Address = $addr; Protocol = 'Raw'; PortNumber = 9100; SnmpEnabled = $false }
                }
                $steps += [pscustomobject][ordered]@{ Kind = 'AddPrinter'; Name = $queue; DriverName = $driverName; PortName = $portName }
            } elseif ($isSuite) {
                $queue = ''
                $notes += "The manufacturer's software sets up the printer itself. This tool then finds it by its address."
            } else {
                throw "option '$printId' names no driver"
            }
        }
    }

    # ----- scan track -----
    if ($scanId -and $scanId -ine $printId) {
        $so = Get-PiPlanOption $Plan $scanId
        if ($null -eq $so) { throw "plan.json has no option '$scanId'" }
        $se = Get-PiGetOptionEntry $Get $scanId
        $spkg = Get-PiProp $so 'Package'
        $stype = [string](Get-PiProp $spkg 'InstallerType' 'None')
        $smethod = [string](Get-PiProp $so 'Method' '')
        if ($smethod -ne 'DriverlessScan') {
            if ($stype -eq 'Inf' -or $stype -eq 'Zip') {
                $sinf = ''; if ($null -ne $se) { $sinf = [string](Get-PiProp $se 'ScanInf' '') }
                if (-not $sinf) { throw "no scan INF was found for option '$scanId'" }
                $steps += [pscustomobject][ordered]@{ Kind = 'StageInf'; Inf = $sinf }
            } elseif ($stype -eq 'Exe' -or $stype -eq 'Msi') {
                if ($null -eq $se) { throw "no get result for option '$scanId'" }
                $st = & $installerStep $se $spkg
                if ($st.Interactive) { $interactive = $true }
                $steps += $st
            } elseif ($stype -eq 'StoreApp') {
                throw 'Store apps are not installed by this tool'
            }
        }
    }

    # ----- requirements -----
    $archs = $null
    foreach ($o in @($po) + @($(if ($scanId -and $scanId -ine $printId) { Get-PiPlanOption $Plan $scanId }))) {
        if ($null -eq $o) { continue }
        $t = [string](Get-PiProp (Get-PiProp $o 'Package') 'InstallerType' 'None')
        if ($t -eq 'None') { continue }
        $list = @(ConvertTo-PiArray (Get-PiProp (Get-PiProp $o 'Package') 'Architectures'))
        if ($list.Count -eq 0) { $list = @([string](Get-PiProp $Pc 'Architecture' 'x64')) }
        if ($null -eq $archs) { $archs = @($list) } else { $archs = @($archs | Where-Object { $list -contains $_ }) }
    }
    if ($null -eq $archs) { $archs = @('x64', 'ARM64', 'x86') }
    $req = [pscustomobject][ordered]@{
        Architecture = @($archs); ProtectedPrintMode = [bool](Get-PiProp $Pc 'ProtectedPrintMode' $false)
        IppOnly = ($method -eq 'Ipp'); NeedsReachable = $needsReach; Interactive = $interactive
    }
    return [pscustomobject]@{ Steps = @($steps); Queue = $queue; Requirements = $req; Notes = @($notes) }
}

function Get-PiQueueFromSteps {
    param($Steps)
    $q = ''
    foreach ($s in @(ConvertTo-PiArray $Steps)) {
        switch ([string](Get-PiProp $s 'Kind' '')) {
            'AddPrinter' { $q = [string](Get-PiProp $s 'Name' '') }
            'AddIppPrinter' { $q = [string](Get-PiProp $s 'Name' '') }
            'AddConnection' { $q = [string](Get-PiProp $s 'Path' '') }
            'WaitUsbDevice' { $q = [string](Get-PiProp $s 'QueueName' '') }
        }
    }
    return $q
}

function Resolve-PiAttemptQueue {
    # The queue this attempt made: created.json first, then the step list, then a match on the address.
    param([string]$RunRoot, [int]$Attempt, $Device, $Plan)
    $items = @(Get-PiCreated -RunRoot $RunRoot -Attempt $Attempt | Where-Object { [string]$_.Kind -in @('Queue', 'Connection') -and -not (Get-PiProp $_ 'Removed' $false) })
    if ($items.Count -gt 0) { return [string]$items[$items.Count - 1].Name }
    $doc = Read-PiJson -Path (Join-Path $RunRoot ('steps-attempt-{0}.json' -f $Attempt))
    if ($null -ne $doc) {
        $q = Get-PiQueueFromSteps (Get-PiProp $doc 'Steps')
        if ($q -and $null -ne (Invoke-PiOs 'GetPrinter' @{ Name = $q })) { return $q }
    }
    $addr = [string](Get-PiProp $Device 'Address' '')
    $pp = Get-PiProp $Plan 'Printer'
    foreach ($p in @(Invoke-PiOs 'GetPrinters')) {
        if ($addr -and ([string]$p.PortName).IndexOf($addr, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return [string]$p.Name }
    }
    $model = [string](Get-PiProp $pp 'Model' ''); $vendor = [string](Get-PiProp $pp 'Vendor' '')
    if ($model) {
        foreach ($p in @(Invoke-PiOs 'GetPrinters')) {
            if (Test-PiUsbNameMatch ([string]$p.Name) $vendor $model) { return [string]$p.Name }
        }
    }
    return ''
}

# ---------------------------------------------------------------------------------------------
# INF reading and package inspection (5-Get)
# ---------------------------------------------------------------------------------------------
function ConvertTo-PiInfArch {
    param([string]$Decoration)
    switch -Regex ($Decoration) {
        '(?i)^NTamd64' { return 'x64' }
        '(?i)^NTarm64' { return 'ARM64' }
        '(?i)^NTx86' { return 'x86' }
        '(?i)^NTia64' { return 'ia64' }
        default { return 'any' }
    }
}

function Read-PiInfText {
    # Parses INF text. Returns @{ Class; Catalogs; Models = @(@{Name;Arch}); Archs }.
    param([Parameter(Mandatory = $true)][string]$Text)
    $sections = @{}; $order = @(); $cur = ''
    foreach ($raw in ($Text -split "`r?`n")) {
        $line = $raw
        # strip ; comments outside double quotes
        $sb = New-Object Text.StringBuilder; $inq = $false
        foreach ($ch in $line.ToCharArray()) {
            if ($ch -eq '"') { $inq = -not $inq }
            if ($ch -eq ';' -and -not $inq) { break }
            [void]$sb.Append($ch)
        }
        $line = $sb.ToString().Trim()
        if (-not $line) { continue }
        if ($line.StartsWith('[') -and $line.EndsWith(']')) {
            $cur = $line.Substring(1, $line.Length - 2).Trim().ToLowerInvariant()
            if (-not $sections.ContainsKey($cur)) { $sections[$cur] = @(); $order += $cur }
            continue
        }
        if ($cur) { $sections[$cur] = @($sections[$cur]) + $line }
    }
    $strings = @{}
    if ($sections.ContainsKey('strings')) {
        foreach ($l in @($sections['strings'])) {
            $m = [regex]::Match($l, '^([^=\s]+)\s*=\s*(.*)$')
            if ($m.Success) { $strings[$m.Groups[1].Value.ToLowerInvariant()] = $m.Groups[2].Value.Trim().Trim('"') }
        }
    }
    $resolve = {
        param([string]$s)
        $s = $s.Trim()
        $mm = [regex]::Match($s, '^%([^%]+)%$')
        if ($mm.Success) { $k = $mm.Groups[1].Value.ToLowerInvariant(); if ($strings.ContainsKey($k)) { return $strings[$k] } return $mm.Groups[1].Value }
        return $s.Trim('"')
    }
    $class = ''; $cats = @()
    if ($sections.ContainsKey('version')) {
        foreach ($l in @($sections['version'])) {
            $m = [regex]::Match($l, '^(?i)Class\s*=\s*"?([^"\s]+)"?')
            if ($m.Success) { $class = $m.Groups[1].Value }
            $m = [regex]::Match($l, '^(?i)ClassGuid\s*=\s*\{?([0-9A-Fa-f\-]+)\}?')
            if ($m.Success -and -not $class) {
                if ($m.Groups[1].Value -ieq '4D36E979-E325-11CE-BFC1-08002BE10318') { $class = 'Printer' }
                elseif ($m.Groups[1].Value -ieq '6BDD1FC6-810F-11D0-BEC7-08002BE2092F') { $class = 'Image' }
            }
            $m = [regex]::Match($l, '^(?i)CatalogFile(?:\.[A-Za-z0-9]+)?\s*=\s*"?([^"]+?)"?\s*$')
            if ($m.Success) { $cats += $m.Groups[1].Value.Trim() }
        }
    }
    $models = @(); $archs = @()
    if ($sections.ContainsKey('manufacturer')) {
        foreach ($l in @($sections['manufacturer'])) {
            $m = [regex]::Match($l, '^[^=]+=\s*([^,]+)((?:\s*,\s*[^,]+)*)$')
            if (-not $m.Success) { continue }
            $base = $m.Groups[1].Value.Trim().ToLowerInvariant()
            $decos = @(($m.Groups[2].Value -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            $targets = @()
            if ($decos.Count -eq 0) { $targets += @{ Section = $base; Arch = 'any' } }
            else { foreach ($d in $decos) { $targets += @{ Section = ($base + '.' + $d.ToLowerInvariant()); Arch = (ConvertTo-PiInfArch $d) } } }
            foreach ($t in $targets) {
                if ($t.Arch -ne 'any' -and $archs -notcontains $t.Arch) { $archs += $t.Arch }
                if ($t.Arch -eq 'any' -and $archs -notcontains 'any') { $archs += 'any' }
                if (-not $sections.ContainsKey($t.Section)) { continue }
                foreach ($ml in @($sections[$t.Section])) {
                    $mm = [regex]::Match($ml, '^\s*("[^"]*"|%[^%]+%|[^=]+?)\s*=')
                    if ($mm.Success) { $models += @{ Name = (& $resolve $mm.Groups[1].Value); Arch = $t.Arch } }
                }
            }
        }
    }
    return [pscustomobject]@{ Class = $class; Catalogs = @($cats); Models = @($models); Archs = @($archs) }
}

function Read-PiInfInfo {
    param([Parameter(Mandatory = $true)][string]$Path)
    $text = [IO.File]::ReadAllText($Path)
    return (Read-PiInfText -Text $text)
}

function Get-PiInfMatchScore {
    # 3 = a model has exactly this driver name, 2 = names contain each other, 1 = the file name is the hint.
    param($Info, [string]$InfPath, [string]$DriverName, [string]$InfHint, [string]$Arch)
    $best = 0; $matched = ''
    foreach ($m in @($Info.Models)) {
        if ($Arch -and $m.Arch -ne 'any' -and $m.Arch -ne $Arch) { continue }
        $n = [string]$m.Name
        $s = 0
        if ($DriverName -and $n -ieq $DriverName) { $s = 3 }
        elseif ($DriverName -and $n -and ($n.IndexOf($DriverName, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $DriverName.IndexOf($n, [StringComparison]::OrdinalIgnoreCase) -ge 0)) { $s = 2 }
        if ($s -gt $best) { $best = $s; $matched = $n }
    }
    if ($best -eq 0 -and $InfHint) {
        $leaf = Split-Path -Leaf $InfPath
        if ($leaf -ieq $InfHint -or $leaf -like $InfHint) {
            $archOk = $false
            foreach ($m in @($Info.Models)) { if (-not $Arch -or $m.Arch -eq 'any' -or $m.Arch -eq $Arch) { $archOk = $true; if (-not $matched) { $matched = [string]$m.Name } } }
            if ($archOk) { $best = 1 }
        }
    }
    return [pscustomobject]@{ Score = $best; Model = $matched }
}

function Find-PiPackageInfs {
    # INFs under Root of the given class (Printer | Image), best match first. Only scored matches are returned.
    param([Parameter(Mandatory = $true)][string]$Root, [Parameter(Mandatory = $true)][ValidateSet('Printer', 'Image')][string]$Class,
          [string]$DriverName = '', [string]$InfHint = '', [string]$Arch = '')
    $out = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.inf' -ErrorAction SilentlyContinue)) {
        $info = $null
        try { $info = Read-PiInfInfo -Path $f.FullName } catch { continue }
        if ([string]$info.Class -ine $Class) { continue }
        $sc = Get-PiInfMatchScore -Info $info -InfPath $f.FullName -DriverName $DriverName -InfHint $InfHint -Arch $Arch
        if ($sc.Score -le 0) { continue }
        $out += [pscustomobject]@{ Path = $f.FullName; Class = $Class; Score = [int]$sc.Score; Model = [string]$sc.Model; Catalogs = @($info.Catalogs); Archs = @($info.Archs) }
    }
    return @($out | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'Path'; Descending = $false })
}

function Test-PiCatalogSignature {
    # The INF's catalog must carry a valid signature by the vendor (or Microsoft WHQL).
    # Returns @{ Ok; Signer; Reason; Catalog }.
    param([Parameter(Mandatory = $true)][string]$InfPath, $Catalogs, [Parameter(Mandatory = $true)][string]$Vendor,
          [string[]]$ExtraSigners = @(), [string]$Root = '', $Policy = $null)
    $r = @{ Ok = $false; Signer = ''; Reason = ''; Catalog = '' }
    $cats = @(ConvertTo-PiArray $Catalogs | Where-Object { $_ })
    if ($cats.Count -eq 0) { $r.Reason = 'the INF names no catalog file (unsigned package)'; return $r }
    $dir = Split-Path -Parent $InfPath
    foreach ($c in $cats) {
        $cp = Join-Path $dir $c
        if (-not (Test-Path -LiteralPath $cp) -and $Root) {
            $hit = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter $c -ErrorAction SilentlyContinue | Select-Object -First 1)
            if ($hit.Count -gt 0) { $cp = $hit[0].FullName }
        }
        if (-not (Test-Path -LiteralPath $cp)) { $r.Reason = "catalog file $c is missing"; return $r }
        $v = Test-PiVendorSignature -Path $cp -Vendor $Vendor -ExtraSigners $ExtraSigners -Policy $Policy
        if (-not $v.Ok) { $v = Test-PiVendorSignature -Path $cp -Vendor 'microsoft' -Policy $Policy }
        $r.Catalog = $cp; $r.Signer = [string]$v.Signer
        if (-not $v.Ok) { $r.Reason = ('catalog {0}: {1}' -f $c, $v.Reason); return $r }
    }
    $r.Ok = $true; $r.Reason = 'catalog signed by ' + $r.Signer
    return $r
}

# ---------------------------------------------------------------------------------------------
# Undo
# ---------------------------------------------------------------------------------------------
function Invoke-PiUndoOne {
    param($Item, [string]$RunRoot)
    $kind = [string]$Item.Kind; $name = [string]$Item.Name
    switch ($kind) {
        'Queue' {
            if ($null -eq (Invoke-PiOs 'GetPrinter' @{ Name = $name })) { return 'already gone' }
            Invoke-PiOs 'RemovePrinter' @{ Name = $name } | Out-Null; return 'queue removed'
        }
        'Port' {
            if (-not (Invoke-PiOs 'GetPort' @{ Name = $name })) { return 'already gone' }
            Invoke-PiOs 'RemovePort' @{ Name = $name } | Out-Null; return 'port removed'
        }
        'PrinterDriver' {
            if (@(Invoke-PiOs 'GetDriverNames') -notcontains $name) { return 'already gone' }
            $users = @(Invoke-PiOs 'GetPrinters' | Where-Object { [string]$_.DriverName -ieq $name })
            if ($users.Count -gt 0) { return ('kept: queue {0} still uses it' -f $users[0].Name) }
            Invoke-PiOs 'RemovePrinterDriver' @{ Name = $name } | Out-Null; return 'printer driver removed'
        }
        'DriverStore' {
            if (@(Invoke-PiOs 'GetDriverStoreNames') -notcontains $name.ToLowerInvariant()) { return 'already gone' }
            # In use when a queue still uses a printer driver this attempt added.
            $mine = @(Get-PiCreated -RunRoot $RunRoot -Attempt ([int]$Item.Attempt) | Where-Object { [string]$_.Kind -eq 'PrinterDriver' } | ForEach-Object { [string]$_.Name })
            $inUse = @(Invoke-PiOs 'GetPrinters' | Where-Object { $mine -contains [string]$_.DriverName })
            if ($inUse.Count -gt 0) { return ('kept: queue {0} still uses a driver from it' -f $inUse[0].Name) }
            $r = Invoke-PiOs 'DeleteDriverStore' @{ Name = $name }
            if ([int]$r.ExitCode -ne 0 -and [int]$r.ExitCode -ne 3010) { throw ('pnputil /delete-driver exit {0}: {1}' -f $r.ExitCode, ([string]$r.Output).Trim()) }
            return 'driver package deleted from the driver store'
        }
        'Software' {
            $us = [string](Get-PiProp (Get-PiProp $Item 'Detail') 'UninstallString' '')
            if (-not $us) { throw 'no uninstall string was recorded; remove it in Programs and Features' }
            $rc = [int](Invoke-PiOs 'RunUninstall' @{ UninstallString = $us })
            if ($rc -ne 0 -and $rc -ne 3010 -and $rc -ne 1641) { throw "uninstall ended with exit code $rc" }
            return 'software uninstalled'
        }
        'Connection' {
            Invoke-PiOs 'PrintUiGd' @{ Path = $name } | Out-Null
            if ($null -ne (Invoke-PiOs 'GetPrinter' @{ Name = $name })) { try { Invoke-PiOs 'RemovePrinter' @{ Name = $name } | Out-Null } catch { } }
            Invoke-PiOs 'RestartSpooler' | Out-Null
            return 'per-machine connection removed'
        }
        'UserTask' {
            try { Invoke-PiOs 'UnregisterTask' @{ Name = $name } | Out-Null; return 'scheduled task removed' } catch { return 'task already gone' }
        }
        'Setting' {
            $d = Get-PiProp $Item 'Detail'
            $action = [string](Get-PiProp $d 'Action' '')
            $before = Get-PiProp $d 'Before'
            if ($action -eq 'ReplacedQueue') {
                $bn = [string](Get-PiProp $before 'Name' '')
                if (-not $bn) { throw 'the old queue name was not recorded' }
                if ($null -ne (Invoke-PiOs 'GetPrinter' @{ Name = $bn })) { return 'old queue already present' }
                $drv = [string](Get-PiProp $before 'DriverName' ''); $port = [string](Get-PiProp $before 'PortName' '')
                if (@(Invoke-PiOs 'GetDriverNames') -notcontains $drv -or -not (Invoke-PiOs 'GetPort' @{ Name = $port })) { throw "cannot recreate '$bn': its driver or port is gone" }
                Invoke-PiOs 'AddPrinter' @{ Name = $bn; DriverName = $drv; PortName = $port } | Out-Null
                return 'old queue recreated'
            }
            if ($action -eq 'PrintConfiguration') {
                $q = [string](Get-PiProp $d 'Queue' '')
                if ($null -eq (Invoke-PiOs 'GetPrinter' @{ Name = $q })) { return 'queue gone, nothing to restore' }
                Invoke-PiOs 'SetPrintConfiguration' @{ Queue = $q; PaperSize = [string](Get-PiProp $before 'PaperSize' ''); DuplexingMode = [string](Get-PiProp $before 'DuplexingMode' '') } | Out-Null
                return 'print defaults restored'
            }
            return 'unknown setting; nothing done'
        }
        'ScanDevice' { return 'nothing to remove (Windows removes the scanner with its driver)' }
        default { throw "unknown kind $kind" }
    }
}

function Get-PiCreatedText {
    # One created.json item in words, for the console: 'the printer "Brother QL-700"'. Technical names (oemNN.inf,
    # port names) stay in the log.
    param($Item)
    $name = [string](Get-PiProp $Item 'Name' '')
    switch ([string](Get-PiProp $Item 'Kind' '')) {
        'Queue' { return ('the printer "{0}"' -f $name) }
        'PrinterDriver' { return ('the printer driver "{0}"' -f $name) }
        'Port' { return 'the printer port' }
        'DriverStore' { return 'the driver package' }
        'Connection' { return 'the shared printer connection' }
        'Software' { return ('the printer software "{0}"' -f $name) }
        'ScanDevice' { return 'the scanner' }
        'UserTask' { return 'the scheduled task for the default printer' }
        'Setting' { return 'a setting that was changed' }
    }
    return 'an item'
}

function Get-PiUndoSentence {
    # What Invoke-PiUndoOne did, in a sentence for the technician.
    param($Item, [string]$Message)
    $what = Get-PiCreatedText $Item
    if ($Message -like 'already gone*' -or $Message -like 'task already gone*') { return ('{0} was already gone.' -f ($what.Substring(0, 1).ToUpperInvariant() + $what.Substring(1))) }
    switch ([string](Get-PiProp $Item 'Kind' '')) {
        'Setting' {
            $d = Get-PiProp $Item 'Detail'
            if ([string](Get-PiProp $d 'Action' '') -eq 'ReplacedQueue') { return ('Put back the old printer "{0}".' -f (Get-PiProp (Get-PiProp $d 'Before') 'Name' '')) }
            return "Put the printer's paper and two-sided settings back as they were."
        }
        'Software' { return ('Uninstalled {0}.' -f $what) }
        'ScanDevice' { return 'Nothing to remove for the scanner: Windows removes it with its driver.' }
    }
    return ('Removed {0}.' -f $what)
}

function Show-PiManualDownload {
    # The technician has to download the driver by hand. Prints the two lines the window turns into buttons
    # (exact prefixes, own line each - CONTRACTS.md "Console text") and opens the page in the signed-in user's
    # normal browser. The script runs elevated, so the page is handed to explorer.exe (the command layer's
    # OpenUrl), never started directly.
    param([string]$Vendor = '', [string]$Model = '', [string]$SupportUrl = '', [Parameter(Mandatory = $true)][string]$Folder)
    $vn = Get-PiVendorName $Vendor
    $who = 'The driver'; if ($vn) { $who = $vn + "'s driver" }
    Write-PiLog ('{0} has to be downloaded by hand (there is no direct download, or a web filter blocked it).' -f $who) -Show
    $hasPage = ($SupportUrl -match '^https://[^\s"]+$')
    if ($hasPage) { Write-Host ('  Download page: ' + $SupportUrl) }
    Write-Host ('  Save the file in: ' + $Folder)
    if ($hasPage) {
        $opened = $false
        try { $opened = [bool](Invoke-PiOs 'OpenUrl' @{ Url = $SupportUrl }) } catch { $opened = $false }
        if ($opened) { Write-PiLog 'The page was opened in your browser.' -Show } else { Write-PiLog 'Open the page from the link above.' -Show }
    }
    $for = 'this printer'; if ($Model) { $for = 'the ' + $Model }
    if ($hasPage) { Write-PiLog ('Download the driver for {0} from the page, save it in that folder, then come back here.' -f $for) -Show }
    else { Write-PiLog ('Download the driver for {0} from the manufacturer''s website, save it in that folder, then come back here.' -f $for) -Show }
}

function Invoke-PiUndo {
    # Removes items from created.json in reverse order (driver-store packages last, once no queue or driver
    # of this run is left that could still use them). Attempt -1 = every attempt. Marks "Removed": true.
    # An item that is deliberately kept (still in use) is logged, not marked, and not counted as a failure.
    # Returns @{ Total; Removed; Kept; Failed }.
    param([Parameter(Mandatory = $true)][string]$RunRoot, [int]$Attempt = -1)
    $path = Join-Path $RunRoot 'created.json'
    $doc = Read-PiJson -Path $path
    $removed = 0; $failed = 0; $kept = 0; $total = 0
    if ($null -eq $doc) { Write-PiLog 'Nothing was installed, so there is nothing to remove.' -Show; return [pscustomobject]@{ Total = 0; Removed = 0; Kept = 0; Failed = 0 } }
    $items = @(ConvertTo-PiArray (Get-PiProp $doc 'Items'))
    $order = @()
    for ($i = $items.Count - 1; $i -ge 0; $i--) { if ([string]$items[$i].Kind -ne 'DriverStore') { $order += $i } }
    for ($i = $items.Count - 1; $i -ge 0; $i--) { if ([string]$items[$i].Kind -eq 'DriverStore') { $order += $i } }
    foreach ($i in $order) {
        $it = $items[$i]
        if ($Attempt -ge 0 -and [int]$it.Attempt -ne $Attempt) { continue }
        if (Get-PiProp $it 'Removed' $false) { continue }
        $total++
        try {
            $msg = [string](Invoke-PiUndoOne -Item $it -RunRoot $RunRoot)
            Write-PiLog ("undo {0} '{1}': {2}" -f $it.Kind, $it.Name, $msg)
            if ($msg -like 'kept*') {
                $kept++
                Write-PiLog ('Kept {0}, because a printer on this PC still uses it.' -f (Get-PiCreatedText $it)) -Level Warn -Show
                continue
            }
            Write-PiLog (Get-PiUndoSentence -Item $it -Message $msg) -Level Ok -Show
            Add-Member -InputObject $it -NotePropertyName Removed -NotePropertyValue $true -Force
            $removed++
            Write-PiJson -Path $path -Object ([pscustomobject]@{ SchemaVersion = 1; Items = $items })
        } catch {
            $failed++
            Write-PiLog ("undo {0} '{1}' FAILED: {2}" -f $it.Kind, $it.Name, $_.Exception.Message) -Level Error
            Write-PiLog ('Could not remove {0}. Remove it by hand (Settings, Printers and scanners, or Programs and Features).' -f (Get-PiCreatedText $it)) -Level Error -Show
        }
    }
    return [pscustomobject]@{ Total = $total; Removed = $removed; Kept = $kept; Failed = $failed }
}

# ---------------------------------------------------------------------------------------------
# Test helpers (8-Test)
# ---------------------------------------------------------------------------------------------
function Wait-PiTestPageJob {
    # Watches the queue after PrintTestPage. Returns @{ Result = 'Printed'|'Failed'; Detail }.
    param([Parameter(Mandatory = $true)][string]$Queue, [int]$MaxSeconds = 90, [int]$SeeJobSeconds = 12, [int]$Step = 2)
    $t = 0; $seen = $false; $badFor = 0
    while ($t -le $MaxSeconds) {
        $jobs = @(Invoke-PiOs 'GetPrintJobs' @{ Queue = $Queue })
        if ($jobs.Count -gt 0) {
            $seen = $true
            $bad = @($jobs | Where-Object { [string]$_.JobStatus -match 'Error|Offline|PaperOut|UserIntervention|Blocked' })
            if ($bad.Count -gt 0) { $badFor += $Step } else { $badFor = 0 }
            if ($badFor -ge 10) { return [pscustomobject]@{ Result = 'Failed'; Detail = ('the test page job is stuck: ' + [string]$bad[0].JobStatus) } }
        } else {
            $st = [string](Invoke-PiOs 'GetPrinterStatus' @{ Name = $Queue })
            if ($st -match 'Error|Offline|PaperJam|PaperOut|NoToner|DoorOpen|NotAvailable') {
                return [pscustomobject]@{ Result = 'Failed'; Detail = ('the queue reports ' + $st) }
            }
            if ($seen) { return [pscustomobject]@{ Result = 'Printed'; Detail = 'the job left the queue with no error' } }
            if ($t -ge $SeeJobSeconds) { return [pscustomobject]@{ Result = 'Printed'; Detail = 'the job was never seen waiting; the queue is healthy (it finished quickly)' } }
        }
        Invoke-PiOs 'Sleep' @{ Seconds = $Step } | Out-Null
        $t += $Step
    }
    return [pscustomobject]@{ Result = 'Failed'; Detail = ('the test page was still in the queue after {0} seconds' -f $MaxSeconds) }
}

function Test-PiScannerListed {
    param([string]$Vendor, [string]$Model)
    foreach ($n in @(Invoke-PiOs 'GetScannerNames')) {
        if (Test-PiUsbNameMatch ([string]$n) $Vendor $Model) { return $true }
    }
    return $false
}

# ---------------------------------------------------------------------------------------------
# Recipe (9-Report) and its check (Apply-Recipe)
# ---------------------------------------------------------------------------------------------
function ConvertTo-PiRecipePath {
    # package\attempt-0\<opt>\x\y.inf -> package\<opt>\x\y.inf
    param([string]$Path)
    return ($Path -replace '^(?i)package\\attempt-\d+\\', 'package\')
}

function Get-PiFileSha256 {
    param([string]$Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead($Path)
    try { return (([BitConverter]::ToString($sha.ComputeHash($fs))) -replace '-', '').ToLowerInvariant() }
    finally { $fs.Close(); $sha.Dispose() }
}

function New-PiRecipe {
    # Builds <RunRoot>\recipe from steps-attempt-<n>.json. Returns @{ Recipe; Pushable; PushNotes }.
    param([Parameter(Mandatory = $true)][string]$RunRoot, [Parameter(Mandatory = $true)][int]$Attempt,
          [Parameter(Mandatory = $true)]$Plan, $Device, $Pc, [string]$QueueName = '')
    $stepsDoc = Read-PiJson -Path (Join-Path $RunRoot ('steps-attempt-{0}.json' -f $Attempt))
    if ($null -eq $stepsDoc) { throw "steps-attempt-$Attempt.json is missing" }
    $recipeDir = Join-Path $RunRoot 'recipe'
    if (Test-Path -LiteralPath $recipeDir) { Remove-Item -LiteralPath $recipeDir -Recurse -Force }
    New-Item -ItemType Directory -Path $recipeDir -Force | Out-Null
    $pkgRoot = Join-Path $RunRoot 'package'
    $steps = @(ConvertTo-PiArray (Get-PiProp $stepsDoc 'Steps'))

    # directories holding the files the steps reference
    $dirs = @()
    foreach ($s in $steps) {
        $rel = ''
        $k = [string](Get-PiProp $s 'Kind' '')
        if ($k -eq 'StageInf') { $rel = [string](Get-PiProp $s 'Inf' '') }
        if ($k -eq 'RunInstaller') { $rel = [string](Get-PiProp $s 'File' '') }
        if (-not $rel) { continue }
        $full = Join-Path $RunRoot $rel
        if (-not (Test-Path -LiteralPath $full)) { throw "step file missing from the run: $rel" }
        $d = Split-Path -Parent $full
        if ($d.TrimEnd('\') -ieq $pkgRoot.TrimEnd('\')) { throw "refusing to copy the whole package folder for $rel" }
        $dirs += $d.TrimEnd('\')
    }
    $dirs = @($dirs | Sort-Object -Unique)
    $top = @()
    foreach ($d in $dirs) {
        $inner = $false
        foreach ($o in $dirs) { if ($o -ne $d -and $d.StartsWith($o + '\', [StringComparison]::OrdinalIgnoreCase)) { $inner = $true } }
        if (-not $inner) { $top += $d }
    }
    $files = @()
    foreach ($d in $top) {
        $rel = $d.Substring($RunRoot.TrimEnd('\').Length + 1)
        $newRel = ConvertTo-PiRecipePath $rel
        $dest = Join-Path $recipeDir $newRel
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
        Copy-Item -Path (Join-Path $d '*') -Destination $dest -Recurse -Force
        foreach ($f in @(Get-ChildItem -LiteralPath $dest -Recurse -File)) {
            $files += [ordered]@{ Path = $f.FullName.Substring($recipeDir.Length + 1); Sha256 = (Get-PiFileSha256 $f.FullName) }
        }
    }
    $newSteps = @()
    foreach ($s in $steps) {
        $h = [ordered]@{}
        foreach ($p in $s.PSObject.Properties) { $h[$p.Name] = $p.Value }
        if ($h.Contains('Inf')) { $h['Inf'] = ConvertTo-PiRecipePath ([string]$h['Inf']) }
        if ($h.Contains('File')) { $h['File'] = ConvertTo-PiRecipePath ([string]$h['File']) }
        $newSteps += $h
    }

    # pushability
    $pushable = $true; $notes = @()
    if (@($steps | Where-Object { [string](Get-PiProp $_ 'Kind' '') -eq 'WaitUsbDevice' }).Count -gt 0) { $pushable = $false; $notes += 'A USB printer is plugged into one PC; install it on each PC with the portable kit.' }
    if (@($steps | Where-Object { [string](Get-PiProp $_ 'Kind' '') -eq 'RunInstaller' -and [bool](Get-PiProp $_ 'Interactive' $false) }).Count -gt 0) { $pushable = $false; $notes += "The manufacturer's installer opens its own window and cannot run from another PC. Use the portable kit instead." }

    $req = Get-PiProp $stepsDoc 'Requirements'
    $pp = Get-PiProp $Plan 'Printer'
    $recipe = [ordered]@{
        SchemaVersion = 1; ToolVersion = (Get-PiVersion); CreatedOn = [string](Get-PiProp $Pc 'ComputerName' $env:COMPUTERNAME)
        CreatedAt = (Get-Date -Format 's')
        Printer = [ordered]@{ Connection = [string](Get-PiProp $pp 'Connection' ''); Address = [string](Get-PiProp $pp 'Address' ''); SharePath = [string](Get-PiProp $pp 'SharePath' '')
            Vendor = [string](Get-PiProp $pp 'Vendor' ''); Model = [string](Get-PiProp $pp 'Model' ''); QueueName = $QueueName }
        Requirements = $req
        Pushable = $pushable; PushNotes = ($notes -join ' ')
        Steps = @($newSteps); PackageFiles = @($files)
    }
    Write-PiJson -Path (Join-Path $recipeDir 'recipe.json') -Object $recipe
    return [pscustomobject]@{ Recipe = $recipe; Pushable = $pushable; PushNotes = ($notes -join ' ') }
}

function Test-PiRecipeFits {
    # Apply-Recipe check. Returns @{ Fits; Problems[] }.
    param([Parameter(Mandatory = $true)][string]$RecipeDir, [Parameter(Mandatory = $true)]$Recipe,
          [string]$Architecture = '', [Nullable[bool]]$ProtectedPrintMode = $null, [switch]$SkipReachable)
    $problems = @()
    $req = Get-PiProp $Recipe 'Requirements'
    if (-not $Architecture) { $Architecture = Get-PiArchitectureName }
    if ($null -eq $ProtectedPrintMode) { $ProtectedPrintMode = Get-PiProtectedPrintMode }
    $archs = @(ConvertTo-PiArray (Get-PiProp $req 'Architecture'))
    if ($archs.Count -gt 0 -and $archs -notcontains $Architecture) { $problems += ('This PC is {0}, but this install is made for {1}.' -f $Architecture, ($archs -join '/')) }
    if ([bool]$ProtectedPrintMode -and -not [bool](Get-PiProp $req 'IppOnly' $false)) { $problems += 'Windows "protected print mode" is on here, so only driverless (IPP) printing can be used.' }
    foreach ($f in @(ConvertTo-PiArray (Get-PiProp $Recipe 'PackageFiles'))) {
        $p = Join-Path $RecipeDir ([string]$f.Path)
        if (-not (Test-Path -LiteralPath $p)) { $problems += ('A driver file is missing: ' + $f.Path); continue }
        if ((Get-PiFileSha256 $p) -ne ([string]$f.Sha256).ToLowerInvariant()) { $problems += ('A driver file has changed since it was recorded: ' + $f.Path) }
    }
    $reach = [string](Get-PiProp $req 'NeedsReachable' '')
    if ($reach -and -not $SkipReachable) {
        $ok = $false
        foreach ($port in @(9100, 631, 515, 80, 443, 445)) { if (Test-PiTcpPort -HostName $reach -Port $port -TimeoutMs 1200) { $ok = $true; break } }
        if (-not $ok) { $problems += ('The printer at {0} does not answer from this PC.' -f $reach) }
    }
    return [pscustomobject]@{ Fits = ($problems.Count -eq 0); Problems = @($problems) }
}


function Expand-PiZipSafe {
    # Extracts a zip, refusing any entry that would land outside Dest (zip-slip). Returns the entry count.
    param([Parameter(Mandatory = $true)][string]$Zip, [Parameter(Mandatory = $true)][string]$Dest)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (-not (Test-Path -LiteralPath $Dest)) { New-Item -ItemType Directory -Path $Dest -Force | Out-Null }
    $root = [IO.Path]::GetFullPath($Dest).TrimEnd('\') + '\'
    $za = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        foreach ($e in $za.Entries) {
            $full = [IO.Path]::GetFullPath((Join-Path $Dest $e.FullName))
            if (-not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw ('unsafe path in the archive: ' + $e.FullName) }
        }
        $n = $za.Entries.Count
    } finally { $za.Dispose() }
    [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Dest)
    return $n
}

function Get-PiSevenZip {
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not $base) { continue }
        $p = Join-Path $base '7-Zip\7z.exe'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $c = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($c) { return [string]$c.Source }
    return ''
}
Export-ModuleMember -Function Get-PiCreatedText, Get-PiUndoSentence, Show-PiManualDownload
Export-ModuleMember -Function Expand-PiZipSafe, Get-PiSevenZip, Get-PiPlanOption, Get-PiPlanAttempt, Get-PiGetOptionEntry, Get-PiArchitectureName,
    Get-PiProtectedPrintMode, Get-PiFreeQueueName, Find-PiExistingQueues, Resolve-PiQueueDecision, Read-PiAnswerVia,
    Get-PiPortChoice, New-PiInstallSteps, Get-PiQueueFromSteps, Resolve-PiAttemptQueue, Read-PiInfText, Read-PiInfInfo,
    Get-PiInfMatchScore, Find-PiPackageInfs, Test-PiCatalogSignature, Invoke-PiUndoOne, Invoke-PiUndo,
    Wait-PiTestPageJob, Test-PiScannerListed, ConvertTo-PiRecipePath, Get-PiFileSha256, New-PiRecipe, Test-PiRecipeFits
