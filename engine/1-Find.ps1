# 1-Find.ps1 - stage 1: find the printer to install. Writes found.json. Changes nothing on the PC.
# Contract: ..\CONTRACTS.md (found.json, Prompts PickPrinter / NoPrinter).
[CmdletBinding()]
param(
    [string]$RunRoot = '',
    [string]$Target = '',
    [string]$PrintServer = '',
    [switch]$NoScan
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Discovery.psm1') -Force -DisableNameChecking

if (-not $RunRoot) { Exit-Pi -Code BadInput -Message '1-Find: -RunRoot is required.' }
$RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage '1-Find'

function New-FoundEntry {
    param([string]$Connection, [string]$Address = '', [string]$HostName = '', [string]$SharePath = '',
          [string]$UsbInstanceId = '', [string]$Manufacturer = '', [string]$Model = '', [string[]]$Sources = @())
    $id = ''
    if ($Connection -eq 'Network') { $id = 'net-' + $(if ($Address) { $Address } else { $HostName }) }
    elseif ($Connection -eq 'Shared') { $id = 'shared-' + ($SharePath -replace '[^A-Za-z0-9]+', '-').Trim('-') }
    else { $id = 'usb-' + $(if ($UsbInstanceId) { ($UsbInstanceId -replace '[^A-Za-z0-9]+', '-').Trim('-') } else { 'unplugged' }) }
    return [pscustomobject]@{
        Id = $id; Connection = $Connection; Address = $Address; HostName = $HostName; SharePath = $SharePath
        UsbInstanceId = $UsbInstanceId; Manufacturer = $Manufacturer; Model = $Model; Sources = @($Sources)
    }
}

function Get-FoundKey {
    param($E)
    if ($E.Connection -eq 'Network') { return ('net|' + $(if ($E.Address) { $E.Address } else { $E.HostName }).ToLowerInvariant()) }
    if ($E.Connection -eq 'Shared') { return ('shared|' + $E.SharePath.ToLowerInvariant()) }
    return ('usb|' + $E.UsbInstanceId.ToLowerInvariant())
}

$script:Found = New-Object System.Collections.ArrayList

function Add-Found {
    # De-duplicates by address (network), share path (shared) or instance id (USB); merges Sources and blank fields.
    param($Entry)
    $k = Get-FoundKey $Entry
    foreach ($e in $script:Found) {
        if ((Get-FoundKey $e) -eq $k) {
            $e.Sources = @(@($e.Sources) + @($Entry.Sources) | Select-Object -Unique)
            foreach ($f in 'HostName', 'Manufacturer', 'Model', 'UsbInstanceId') {
                if (-not $e.$f -and $Entry.$f) { $e.$f = $Entry.$f }
            }
            return
        }
    }
    [void]$script:Found.Add($Entry)
}

function New-EntryFromTarget {
    # -Target / typed answer: ip, hostname, \\server\queue or usb.
    param([string]$Text, [string]$Source = 'Argument')
    $t = $Text.Trim()
    if ($t -like '\\*') {
        $server = ($t.TrimStart('\') -split '\\')[0]
        $q = ''
        $parts = $t.TrimStart('\') -split '\\', 2
        if ($parts.Count -gt 1) { $q = $parts[1] }
        return (New-FoundEntry -Connection 'Shared' -HostName $server -SharePath $t -Model $q -Sources @($Source))
    }
    if ($t -ieq 'usb') {
        $usb = @(Get-PiUsbPrinters)
        if ($usb.Count -eq 1) {
            return (New-FoundEntry -Connection 'Usb' -UsbInstanceId $usb[0].InstanceId -Manufacturer $usb[0].Manufacturer -Model $usb[0].Model -Sources @($Source, 'Usb'))
        }
        return (New-FoundEntry -Connection 'Usb' -Sources @($Source))
    }
    $ip = $null
    $addr = $t; $hostName = ''
    if (-not [Net.IPAddress]::TryParse($t, [ref]$ip)) {
        $hostName = $t
        try {
            $v4 = @([Net.Dns]::GetHostAddresses($t) | Where-Object { $_.AddressFamily -eq 'InterNetwork' })
            if ($v4.Count -gt 0) { $addr = $v4[0].ToString() } else { Write-PiLog ('Could not resolve {0} to an IPv4 address; keeping the name.' -f $t) -Level Warn -Show }
        } catch { Write-PiLog ('Could not resolve {0}; keeping the name.' -f $t) -Level Warn -Show }
    }
    $ports = Test-PiPortsOpen -Address $addr -Ports @(9100, 631, 80, 515) -TimeoutMs 1500
    $open = @($ports.Keys | Where-Object { $ports[$_] })
    if ($open.Count -eq 0) {
        Write-PiLog ('{0} did not answer on ports 9100, 631, 80 or 515. Writing it anyway; check the address and that the printer is on.' -f $t) -Level Warn -Show
    } else {
        Write-PiLog ('{0} answers on port(s) {1}.' -f $t, (($open | Sort-Object) -join ', ')) -Show
    }
    return (New-FoundEntry -Connection 'Network' -Address $addr -HostName $hostName -Sources @($Source))
}

function Get-EntryName {
    # "Brother NC-9300h": the maker once, then the cleaned model. Never empty.
    param($E)
    $mdl = ConvertTo-PiModelName ([string]$E.Model)
    $name = (@([string]$E.Manufacturer, $mdl) | Where-Object { $_ }) -join ' '
    if (-not $name) { $name = 'Unknown printer' }
    return $name
}

function Get-EntryLabel {
    # One line per printer: name first, then where it is in brackets. The window turns each numbered line
    # "  1. <name>   (<where>)" into a clickable box (gui\steps.json, prompt PickPrinter, Choices) - keep
    # the shape: number, dot, name, then ONE trailing "(...)". How it was found goes to the log only.
    param($E)
    $name = Get-EntryName $E
    Write-PiLog ('found {0} via {1}' -f $name, (@($E.Sources) -join ', '))
    $name = $name.Replace('(', '').Replace(')', '')
    if ($E.Connection -eq 'Network') { return ('{0}   (network, {1})' -f $name, $E.Address) }
    if ($E.Connection -eq 'Shared') { return ('{0}   (shared, {1})' -f $name, $E.SharePath) }
    if (-not $E.UsbInstanceId) { return ('{0}   (USB, not plugged in yet)' -f $name) }
    return ('{0}   (USB)' -f $name)
}

try {
    $selected = -1

    if ($Target) {
        # --- a specific printer was named: no scan ---------------------------------------------
        Write-PiLog ('Target given: {0}' -f $Target) -Show
        if ($Target.Trim() -ieq 'usb') {
            $usb = @(Get-PiUsbPrinters)
            if ($usb.Count -gt 1) {
                foreach ($u in $usb) { Add-Found (New-FoundEntry -Connection 'Usb' -UsbInstanceId $u.InstanceId -Manufacturer $u.Manufacturer -Model $u.Model -Sources @('Argument', 'Usb')) }
            } else {
                if ($usb.Count -eq 0) { Write-PiLog 'No USB printer is plugged in yet; the install will ask for it to be connected.' -Show }
                Add-Found (New-EntryFromTarget -Text $Target)
            }
        } else {
            Add-Found (New-EntryFromTarget -Text $Target)
        }
    } elseif (-not $NoScan) {
        # --- scan ------------------------------------------------------------------------------
        Write-PiLog 'Looking for printers (mDNS, SNMP sweep, USB, existing queues) ...' -Show
        foreach ($m in @(Find-PiMdnsPrinters -WaitMs 3000)) {
            $mfr = $m.UsbMfg; $mdl = $m.UsbMdl
            if (-not $mdl) {
                $ty = $m.Ty
                if (-not $ty) { $ty = $m.Product.Trim('(', ')') }
                if (-not $ty) { $ty = $m.Instance }
                $mdl = $ty
            }
            if (-not $mfr) { $vk = Get-PiVendorKey $mdl; if ($vk -ne 'other') { $mfr = $vk.Substring(0, 1).ToUpperInvariant() + $vk.Substring(1) } }
            Add-Found (New-FoundEntry -Connection 'Network' -Address $m.Address -Manufacturer $mfr -Model (ConvertTo-PiModelName $mdl) -Sources @('Mdns'))
        }
        foreach ($s in @(Find-PiSnmpPrinters -WaitMs 3000)) {
            $d = [string]$s.SysDescr
            $vk = Get-PiVendorKey $d
            $mfr = ''
            if ($vk -ne 'other') { $mfr = $vk.Substring(0, 1).ToUpperInvariant() + $vk.Substring(1) }
            # sysDescr is "Brother NC-9300h, Firmware Ver.Z  ,MID 84U-H7G": keep the part before the first comma.
            $short = ConvertTo-PiModelName (($d -split ',')[0])
            if ($short.Length -gt 50) { $short = $short.Substring(0, 50).Trim() }
            Add-Found (New-FoundEntry -Connection 'Network' -Address $s.Address -Manufacturer $mfr -Model $short -Sources @('Snmp'))
        }
        foreach ($u in @(Get-PiUsbPrinters)) {
            Add-Found (New-FoundEntry -Connection 'Usb' -UsbInstanceId $u.InstanceId -Manufacturer $u.Manufacturer -Model $u.Model -Sources @('Usb'))
        }
        foreach ($q in @(Get-PiExistingQueues)) {
            if (($q.PortType -eq 'TcpIp' -or $q.PortType -eq 'Wsd' -or $q.PortType -eq 'Ipp') -and $q.HostAddress) {
                Add-Found (New-FoundEntry -Connection 'Network' -Address $q.HostAddress -Model (ConvertTo-PiModelName $q.DriverName) -Sources @('ExistingQueue'))
            }
        }
        if ($PrintServer) {
            Write-PiLog ('Reading the queues on print server {0} ...' -f $PrintServer) -Show
            $sq = @(Get-PiExistingQueues -ComputerName $PrintServer)
            if ($sq.Count -eq 0) { Write-PiLog ('No queues read from {0} (unreachable, or no rights).' -f $PrintServer) -Level Warn -Show }
            foreach ($q in $sq) {
                if ($q.PortType -eq 'TcpIp' -and $q.HostAddress) {
                    Add-Found (New-FoundEntry -Connection 'Network' -Address $q.HostAddress -Model (ConvertTo-PiModelName $q.DriverName) -Sources @('PrintServer'))
                } elseif ($q.Shared -and $q.ShareName) {
                    Add-Found (New-FoundEntry -Connection 'Shared' -HostName $PrintServer -SharePath ('\\{0}\{1}' -f $PrintServer, $q.ShareName) -Model (ConvertTo-PiModelName $q.DriverName) -Sources @('PrintServer'))
                }
            }
        }
    } else {
        Write-PiLog 'Scan skipped (-NoScan) and no -Target given.' -Show
    }

    # --- choose ------------------------------------------------------------------------------
    if ($script:Found.Count -eq 1) {
        $selected = 0
        Write-PiLog ('One printer found: {0}' -f (Get-EntryLabel $script:Found[0])) -Level Ok -Show
    } elseif ($script:Found.Count -gt 1) {
        Write-Host ''
        Write-Host 'Printers found:'
        for ($i = 0; $i -lt $script:Found.Count; $i++) { Write-Host ('{0,3}. {1}' -f ($i + 1), (Get-EntryLabel $script:Found[$i])) }
        Write-Host ''
        $ans = Read-PiAnswer -Question 'Type the number of the printer to install, or its IP address (S to stop): '
        if ($ans -ieq 's' -or -not $ans) { Exit-Pi -Code NeedsInput -Message 'Stopped: no printer chosen.' }
        $n = 0
        if ([int]::TryParse($ans, [ref]$n) -and $n -ge 1 -and $n -le $script:Found.Count) {
            $selected = $n - 1
        } else {
            $typed = New-EntryFromTarget -Text $ans
            $key = Get-FoundKey $typed
            Add-Found $typed
            for ($i = 0; $i -lt $script:Found.Count; $i++) { if ((Get-FoundKey $script:Found[$i]) -eq $key) { $selected = $i } }
        }
    } else {
        Write-Host ''
        $ans = Read-PiAnswer -Question "No printer was found. Type the printer's IP address or name (S to stop): "
        if ($ans -ieq 's' -or -not $ans) { Exit-Pi -Code NeedsInput -Message 'Stopped: no printer found and none typed.' }
        Add-Found (New-EntryFromTarget -Text $ans)
        $selected = 0
    }

    $doc = [pscustomobject]@{ SchemaVersion = 1; Selected = $selected; Printers = @($script:Found.ToArray()) }
    Write-PiJson -Path (Join-Path $RunRoot 'found.json') -Object $doc
    Write-PiLog ('Selected: {0}' -f (Get-EntryLabel $script:Found[$selected])) -Level Ok -Show
    Exit-Pi -Code Ok
} catch {
    Exit-Pi -Code Error -Message ('1-Find failed: ' + $_.Exception.Message)
}
