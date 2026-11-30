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
Import-Module (Join-Path $PSScriptRoot 'Find.Helpers.psm1') -Force -DisableNameChecking

# The exact question texts (CONTRACTS.md Prompts PickPrinter / NoPrinter; the window matches them byte for byte).
$PickQuestion = 'Type the number of the printer to install, or its IP address (S to stop): '
$NoneQuestion = "No printer was found. Type the printer's IP address or name (S to stop): "

if (-not $RunRoot) { Exit-Pi -Code BadInput -Message 'The installer was started without a run folder.' }
$RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage '1-Find'

# New-FoundEntry, Get-FoundKey, Get-PiServerQueueEntries and the picker live in Find.Helpers.psm1.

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
            if ($v4.Count -gt 0) { $addr = $v4[0].ToString() } else { Write-PiLog ('Could not find an address for "{0}". Using the name as typed.' -f $t) -Level Warn -Show }
        } catch { Write-PiLog ('Could not find an address for "{0}". Using the name as typed.' -f $t) -Level Warn -Show }
    }
    $ports = Test-PiPortsOpen -Address $addr -Ports @(9100, 631, 80, 515) -TimeoutMs 1500
    $open = @($ports.Keys | Where-Object { $ports[$_] })
    if ($open.Count -eq 0) {
        Write-PiLog ('The printer at {0} did not answer on the network. Check that it is on and the address is right.' -f $t) -Level Warn -Show
        Write-PiLog ('{0}: none of ports 9100, 631, 80, 515 answered; continuing anyway.' -f $t)
    } else {
        Write-PiLog ('The printer at {0} answered.' -f $t) -Show
        Write-PiLog ('{0}: open ports {1}.' -f $t, (($open | Sort-Object) -join ', '))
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

function Get-EntrySentence {
    # "Brother QL-700 on USB" for the one-line messages (not the numbered list).
    param($E)
    $o = [pscustomobject]@{ Manufacturer = [string]$E.Manufacturer; Model = (ConvertTo-PiModelName ([string]$E.Model)); Connection = $E.Connection; Address = $E.Address; SharePath = $E.SharePath }
    return (Get-PiPrinterText $o)
}

function Get-EntryLabel {
    # One line per printer: name first, then where it is in brackets. The window turns each numbered line
    # "  1. <name>   (<where>)" into a clickable box (gui\steps.json, prompt PickPrinter, Choices) - keep
    # the shape: number, dot, name, then ONE trailing "(...)". How it was found goes to the log only.
    param($E)
    $name = Get-EntryName $E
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
        Write-PiLog ('Target given: {0}' -f $Target)
        $tv = Test-PiTargetText $Target
        if (-not $tv.Ok) { Exit-Pi -Code BadInput -Message ('That printer address cannot be used. ' + $tv.Reason) }
        if ($Target.Trim() -ieq 'usb') {
            $usb = @(Get-PiUsbPrinters)
            if ($usb.Count -gt 1) {
                foreach ($u in $usb) { Add-Found (New-FoundEntry -Connection 'Usb' -UsbInstanceId $u.InstanceId -Manufacturer $u.Manufacturer -Model $u.Model -Sources @('Argument', 'Usb')) }
            } else {
                if ($usb.Count -eq 0) { Write-PiLog 'No USB printer is plugged in yet. The install will ask you to plug it in.' -Show }
                Add-Found (New-EntryFromTarget -Text $Target)
            }
        } else {
            Add-Found (New-EntryFromTarget -Text $Target)
        }
    } elseif (-not $NoScan) {
        # --- scan ------------------------------------------------------------------------------
        Write-PiLog 'Looking for printers on the network and on USB...' -Show
        Write-PiLog 'Scan: mDNS, SNMP sweep, USB, existing queues.'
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
            Write-PiLog ('Reading the printers shared by the print server {0}...' -f $PrintServer) -Show
            $sq = @(Get-PiExistingQueues -ComputerName $PrintServer)
            if ($sq.Count -eq 0) { Write-PiLog ('Could not read the printers on {0}. Check the server name and that you have rights on it.' -f $PrintServer) -Level Warn -Show }
            # Shared queues stay shared choices, one per share path (rule in Find.Helpers.psm1).
            foreach ($e in @(Get-PiServerQueueEntries -Queues $sq -Server $PrintServer)) { Add-Found $e }
        }
    } else {
        Write-PiLog 'Not searching for printers, and no printer was given.' -Show
    }

    # --- choose ------------------------------------------------------------------------------
    # A named target that gave exactly one printer is used as it is (scripted runs). Anything else - a scan
    # (even with one result: the printer wanted may be one the scan missed), "usb" with several devices, or
    # nothing found - goes through the picker (boxes in the window, the typed field and Stop). A wrong answer
    # re-asks with the same list: no new scan, no probe of the bad answer (Find.Helpers.psm1).
    foreach ($e in $script:Found) { Write-PiLog ('found {0} via {1}' -f (Get-EntryLabel $e), (@($e.Sources) -join ', ')) }
    if ($Target -and $script:Found.Count -eq 1) {
        $selected = 0
    } else {
        $labels = @(foreach ($e in $script:Found) { Get-EntryLabel $e })
        $pick = Invoke-PiPrinterChoice -Labels $labels -PickQuestion $PickQuestion -NoneQuestion $NoneQuestion
        if ($pick.Kind -eq 'Stop') {
            if ($script:Found.Count -gt 0) { Exit-Pi -Code NeedsInput -Message 'Stopped. No printer was chosen.' }
            Exit-Pi -Code NeedsInput -Message 'Stopped. No printer was found and none was typed.'
        }
        if ($pick.Kind -eq 'Pick') {
            $selected = [int]$pick.Index
        } else {
            $typed = New-EntryFromTarget -Text $pick.Text
            $key = Get-FoundKey $typed
            Add-Found $typed
            for ($i = 0; $i -lt $script:Found.Count; $i++) { if ((Get-FoundKey $script:Found[$i]) -eq $key) { $selected = $i } }
        }
    }

    $doc = [pscustomobject]@{ SchemaVersion = 1; Selected = $selected; Printers = @($script:Found.ToArray()) }
    Write-PiJson -Path (Join-Path $RunRoot 'found.json') -Object $doc
    Write-PiLog ('Using {0}.' -f (Get-EntrySentence $script:Found[$selected])) -Level Ok -Show
    Exit-Pi -Code Ok
} catch {
    Write-PiLog ('1-Find failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'Could not look for printers. The details are in the run log.'
}
