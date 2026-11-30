# 2-Identify.ps1 - stage 2: ask the printer what it is and read the PC. Writes device.json and pc.json.
# Changes nothing on the PC. Contract: ..\CONTRACTS.md (device.json, pc.json).
[CmdletBinding()]
param(
    [string]$RunRoot = '',
    [string]$PrintServer = ''
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Discovery.psm1') -Force -DisableNameChecking

if (-not $RunRoot) { Exit-Pi -Code BadInput -Message 'The installer was started without a run folder.' }
$RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage '2-Identify'

function Get-WppState {
    # Windows protected print mode (Windows 11 24H2+, build 26100). The state is stored under the POLICIES key:
    #   HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Printers\WPP
    #     WindowsProtectedPrintGroupPolicyState  (DWORD, 1 = enabled by policy / the "Configure Windows protected print" setting)
    #     WindowsProtectedPrintMode              (DWORD, 1 = on; written by the Settings app and by the policy)
    #     EnabledBy (DWORD, 2) and WindowsProtectedPrintOobeConfigComplete (DWORD, 1) are companions.
    # Sources found in web research (woshub, elevenforum, kapilarya); NOT confirmed against Microsoft documentation
    # and not tested on a real 24H2 PC. The third candidate (a copy under Control\Print) is a guess and is only read.
    # Any one of the candidates equal to 1 counts as "on". Absent keys = off. Never throws.
    $cands = @(
        @('HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Printers\WPP', 'WindowsProtectedPrintGroupPolicyState'),
        @('HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Printers\WPP', 'WindowsProtectedPrintMode'),
        @('HKLM:\SYSTEM\CurrentControlSet\Control\Print\WPP', 'WindowsProtectedPrintMode')
    )
    foreach ($c in $cands) {
        try {
            $v = (Get-ItemProperty -LiteralPath $c[0] -Name $c[1] -ErrorAction Stop).($c[1])
            Write-PiLog ('Protected print mode value {0}\{1} = {2}' -f $c[0], $c[1], $v)
            if ([int]$v -eq 1) { return $true }
        } catch { }
    }
    return $false
}

function Get-OsArchitecture {
    try {
        $a = [int](Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1).Architecture
        if ($a -eq 12) { return 'ARM64' }
        if ($a -eq 9) { return 'x64' }
        if ($a -eq 0) { return 'x86' }
    } catch { }
    if ($env:PROCESSOR_ARCHITEW6432) { $p = $env:PROCESSOR_ARCHITEW6432 } else { $p = $env:PROCESSOR_ARCHITECTURE }
    if ($p -eq 'ARM64') { return 'ARM64' }
    if ($p -eq 'AMD64') { return 'x64' }
    return 'x86'
}

function Get-ManufacturerFromText {
    param([string]$Text)
    $k = Get-PiVendorKey $Text
    switch ($k) {
        'hp' { return 'HP' }
        'brother' { return 'Brother' }
        'canon' { return 'Canon' }
        'epson' { return 'Epson' }
        'kyocera' { return 'Kyocera' }
        default { return '' }
    }
}

function Join-Words { param([string[]]$W) return ((@($W) | Where-Object { $_ }) -join ' ') }

try {
    $found = Read-PiJson -Path (Join-Path $RunRoot 'found.json')
    if ($null -eq $found) { Exit-Pi -Code BadInput -Message 'No printer has been chosen yet. Run the printer search first.' }
    $printers = @(ConvertTo-PiArray (Get-PiProp $found 'Printers'))
    $sel = [int](Get-PiProp $found 'Selected' -1)
    if ($sel -lt 0 -or $sel -ge $printers.Count) { Exit-Pi -Code BadInput -Message 'No printer has been chosen yet. Run the printer search first.' }
    $f = $printers[$sel]
    $conn = [string](Get-PiProp $f 'Connection' 'Network')
    $address = [string](Get-PiProp $f 'Address' '')
    $hostName = [string](Get-PiProp $f 'HostName' '')
    $sharePath = [string](Get-PiProp $f 'SharePath' '')
    $usbId = [string](Get-PiProp $f 'UsbInstanceId' '')
    Write-PiLog ('Identifying: {0} {1} {2}{3}{4}' -f $conn, $address, $hostName, $sharePath, $usbId)
    $pickedText = Get-PiPrinterText ([pscustomobject]@{ Manufacturer = [string](Get-PiProp $f 'Manufacturer' ''); Model = (ConvertTo-PiModelName ([string](Get-PiProp $f 'Model' ''))); Connection = $conn; Address = $address; SharePath = $sharePath })
    Write-PiLog ('Checking {0}...' -f $pickedText) -Show

    # ---- the PC ---------------------------------------------------------------------------
    Write-PiLog 'Reading the settings of this PC...' -Show
    $os = $null
    try { $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop } catch { }
    $build = 0
    if ($os) { [void][int]::TryParse([string]$os.BuildNumber, [ref]$build) }
    $queues = @(Get-PiExistingQueues)
    $drivers = @(Get-PiInstalledDrivers)
    $wpp = Get-WppState
    $pc = [pscustomobject]@{
        SchemaVersion = 1; ComputerName = $env:COMPUTERNAME
        OsCaption = $(if ($os) { [string]$os.Caption } else { '' }); OsBuild = $build
        Architecture = (Get-OsArchitecture); ProtectedPrintMode = [bool]$wpp
        IsElevated = [bool](Test-PiIsAdmin)
        RunningAs = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        SignedInUser = (Get-PiSignedInUser)
        PsVersion = ('{0}.{1}' -f $PSVersionTable.PSVersion.Major, $PSVersionTable.PSVersion.Minor)
        ExistingQueues = @($queues); InstalledDrivers = @($drivers)
    }
    Write-PiJson -Path (Join-Path $RunRoot 'pc.json') -Object $pc
    Write-PiLog ('PC: {0}, build {1}, {2}, protected print mode {3}, {4} queue(s), {5} driver(s).' -f $pc.OsCaption, $pc.OsBuild, $pc.Architecture, $pc.ProtectedPrintMode, $queues.Count, $drivers.Count)
    Write-PiLog ('This PC runs {0} ({1}).' -f $(if ($pc.OsCaption) { ($pc.OsCaption -replace '^Microsoft\s+', '') } else { 'Windows' }), $pc.Architecture) -Show
    if ($wpp) { Write-PiLog 'Windows protected print mode is on. Only driverless printing (IPP) is allowed on this PC.' -Level Warn -Show }

    # ---- the printer ----------------------------------------------------------------------
    $identifiedBy = New-Object System.Collections.ArrayList
    $server = ''
    $sharedQueues = New-Object System.Collections.ArrayList
    if ($sharePath) {
        [void]$sharedQueues.Add($sharePath)
        $server = $hostName
        if (-not $server) { $server = ($sharePath.TrimStart('\') -split '\\')[0] }
        # Where does the shared queue really print? Take the address from the server's TCP/IP port when readable.
        if (-not $address) {
            $qn = ''
            $pp = $sharePath.TrimStart('\') -split '\\', 2
            if ($pp.Count -gt 1) { $qn = $pp[1] }
            foreach ($q in @(Get-PiExistingQueues -ComputerName $server)) {
                if (($q.ShareName -ieq $qn -or $q.Name -ieq $qn) -and $q.HostAddress) { $address = $q.HostAddress; break }
            }
            if ($address) { Write-PiLog ('The shared queue prints to {0}.' -f $address) }
        }
    }

    $deviceId = ''
    $ippInfo = $null
    $snmpReach = $false; $sysDescr = ''; $sysObj = ''; $hrDescr = ''
    $escl = $false; $wsdScan = $false
    $ports = @{ '9100' = $false; '631' = $false; '515' = $false; '80' = $false; '443' = $false }
    $ippAttrs = @{}
    $mfgGuess = [string](Get-PiProp $f 'Manufacturer' '')
    $mdlGuess = [string](Get-PiProp $f 'Model' '')

    if ($address) {
        Write-PiLog 'Asking the printer what it is...' -Show
        Write-PiLog ('Asking the printer at {0}.' -f $address)
        $ports = Test-PiPortsOpen -Address $address -Ports @(9100, 631, 515, 80, 443) -TimeoutMs 1500
        # SNMP (v1, community public). If sysDescr gets no answer, skip the rest.
        $v = Get-PiSnmpValue -Address $address -Oid '1.3.6.1.2.1.1.1.0'
        if ($null -ne $v) {
            $snmpReach = $true; $sysDescr = [string]$v
            $sysObj = [string](Get-PiSnmpValue -Address $address -Oid '1.3.6.1.2.1.1.2.0')
            $hrDescr = [string](Get-PiSnmpValue -Address $address -Oid '1.3.6.1.2.1.25.3.2.1.3.1')
            foreach ($oid in '1.3.6.1.4.1.2699.1.2.1.2.1.1.3.1', '1.3.6.1.4.1.11.2.3.9.1.1.7.0') {
                if (-not $deviceId) {
                    $d = Get-PiSnmpValue -Address $address -Oid $oid
                    if ($d -and ([string]$d) -match 'MFG:|MANUFACTURER:|MDL:|MODEL:') { $deviceId = [string]$d; [void]$identifiedBy.Add('SnmpDeviceId') }
                }
            }
            [void]$identifiedBy.Add('Snmp')
        }
        # IPP
        $ippInfo = Get-PiIppAttributes -Address $address
        if ($ippInfo) {
            $ippAttrs = $ippInfo.Attrs
            [void]$identifiedBy.Add('Ipp')
            if ($ippAttrs.ContainsKey('printer-device-id') -and @($ippAttrs['printer-device-id'])[0]) {
                $deviceId = [string]@($ippAttrs['printer-device-id'])[0]
            }
        }
        # Scan: eSCL and WS-Discovery scan probe
        $escl = Test-PiEscl -Address $address -Port443Open ([bool]$ports['443'])
        $wsdHits = @(Find-PiWsdScanners -WaitMs 2000)
        $wsdScan = ($wsdHits -contains $address)
        if ($escl) { [void]$identifiedBy.Add('Escl') }
    }
    if ($conn -eq 'Usb') {
        $usb = @(Get-PiUsbPrinters)
        $u = $null
        foreach ($x in $usb) { if ($usbId -and $x.InstanceId -ieq $usbId) { $u = $x } }
        if (-not $u -and $usb.Count -eq 1) { $u = $usb[0]; $usbId = $u.InstanceId }
        if ($u) {
            if (-not $deviceId) { $deviceId = $u.DeviceId1284 }
            if (-not $mfgGuess) { $mfgGuess = $u.Manufacturer }
            if (-not $mdlGuess) { $mdlGuess = $u.Model }
            [void]$identifiedBy.Add('Usb')
        }
    }

    # ---- combine ----------------------------------------------------------------------------
    $idMap = Split-PiDeviceId $deviceId
    $idMfg = ''; $idMdl = ''
    if ($idMap.ContainsKey('MFG')) { $idMfg = [string]$idMap['MFG'] }
    if ($idMap.ContainsKey('MDL')) { $idMdl = [string]$idMap['MDL'] }
    $makeModel = ''
    if ($ippAttrs.ContainsKey('printer-make-and-model')) { $makeModel = [string]@($ippAttrs['printer-make-and-model'])[0] }

    $manufacturer = $idMfg
    if (-not $manufacturer) { $manufacturer = Get-ManufacturerFromText $makeModel }
    if (-not $manufacturer) { $manufacturer = $mfgGuess }
    if (-not $manufacturer) { $manufacturer = Get-ManufacturerFromText (Join-Words @($sysDescr, $hrDescr, $mdlGuess)) }
    $vendor = Get-PiVendorKey $manufacturer
    if ($vendor -eq 'other') { $vendor = Get-PiVendorKey (Join-Words @($makeModel, $hrDescr, $sysDescr, $mdlGuess)) }
    if ($vendor -ne 'other' -and -not $manufacturer) { $manufacturer = Get-ManufacturerFromText $vendor }

    $modelRaw = $makeModel
    if (-not $modelRaw -and $idMdl) { $modelRaw = Join-Words @($manufacturer, $idMdl) }
    if (-not $modelRaw -and $hrDescr) { $modelRaw = $hrDescr }
    if (-not $modelRaw -and $mdlGuess) { $modelRaw = $mdlGuess }
    $model = ''
    if ($idMdl) { $model = ConvertTo-PiModelName $idMdl }
    if (-not $model) { $model = ConvertTo-PiModelName $modelRaw }
    if ($conn -eq 'Shared' -and -not $model -and $mdlGuess) { $model = ConvertTo-PiModelName $mdlGuess }

    # Command sets from the device id, plus what IPP document formats imply.
    $cmds = New-Object System.Collections.ArrayList
    if ($idMap.ContainsKey('CMD')) {
        foreach ($c in ([string]$idMap['CMD']).Split(',')) { $c = $c.Trim().ToUpperInvariant(); if ($c -and -not $cmds.Contains($c)) { [void]$cmds.Add($c) } }
    }
    $docFormats = @()
    if ($ippAttrs.ContainsKey('document-format-supported')) { $docFormats = @($ippAttrs['document-format-supported']) }
    foreach ($df in $docFormats) {
        $c = ''
        if ($df -match '(?i)pclxl') { $c = 'PCLXL' }
        elseif ($df -match '(?i)pcl') { $c = 'PCL' }
        elseif ($df -match '(?i)postscript') { $c = 'POSTSCRIPT' }
        elseif ($df -match '(?i)image/urf') { $c = 'URF' }
        elseif ($df -match '(?i)pwg-raster') { $c = 'PWG' }
        if ($c -and -not $cmds.Contains($c)) { [void]$cmds.Add($c) }
    }

    $features = @(); $versions = @()
    if ($ippAttrs.ContainsKey('ipp-features-supported')) { $features = @($ippAttrs['ipp-features-supported']) }
    if ($ippAttrs.ContainsKey('ipp-versions-supported')) { $versions = @($ippAttrs['ipp-versions-supported']) }
    $ippEverywhere = [bool](($features -contains 'ippeverywhere') -or ($docFormats -contains 'image/urf') -or ($docFormats -contains 'image/pwg-raster'))
    $ippUri = ''
    if ($ippInfo) {
        $ippUri = [string]$ippInfo.Uri
        if ($ippAttrs.ContainsKey('printer-uri-supported')) {
            foreach ($uu in @($ippAttrs['printer-uri-supported'])) { if ($uu -like 'ipp://*' -or $uu -like 'ipps://*') { $ippUri = $uu; break } }
        }
    }

    $isMfp = [bool]($escl -or $wsdScan -or (Test-PiMfpModel -Model (Join-Words @($model, $modelRaw)) -DeviceId $deviceId))

    # Queues on a print server (or existing connections here) that lead to this printer.
    foreach ($q in $queues) {
        if ($q.PortType -eq 'Shared' -and $q.Name -like '\\*' -and $model -and $q.Name -like ('*' + $model + '*') -and -not $sharedQueues.Contains($q.Name)) {
            [void]$sharedQueues.Add($q.Name)
        }
    }
    if ($PrintServer) {
        foreach ($q in @(Get-PiExistingQueues -ComputerName $PrintServer)) {
            $same = ($address -and $q.HostAddress -eq $address)
            if (-not $same -and $model -and $q.ShareName -and ($q.Name -like ('*' + $model + '*') -or $q.DriverName -like ('*' + $model + '*'))) { $same = $true }
            if ($same -and $q.Shared -and $q.ShareName) {
                $p = '\\{0}\{1}' -f $PrintServer, $q.ShareName
                if (-not $sharedQueues.Contains($p)) { [void]$sharedQueues.Add($p) }
            }
        }
    }

    $device = [pscustomobject]@{
        SchemaVersion = 1; Connection = $conn; Address = $address; HostName = $hostName; SharePath = $sharePath
        UsbInstanceId = $usbId; Manufacturer = $manufacturer; Vendor = $vendor; Model = $model; ModelRaw = $modelRaw
        DeviceId1284 = $deviceId; CommandSets = @($cmds.ToArray())
        Ipp = [pscustomobject]@{ Reachable = [bool]$ippInfo; Uri = $ippUri; MakeAndModel = $makeModel; DocumentFormats = @($docFormats); IppEverywhere = $ippEverywhere }
        Snmp = [pscustomobject]@{ Reachable = $snmpReach; SysDescr = $sysDescr; SysObjectId = $sysObj }
        Scan = [pscustomobject]@{ IsMultifunction = $isMfp; Escl = [bool]$escl; WsdScan = [bool]$wsdScan }
        PortsOpen = [pscustomobject]@{ '9100' = [bool]$ports['9100']; '631' = [bool]$ports['631']; '515' = [bool]$ports['515']; '80' = [bool]$ports['80']; '443' = [bool]$ports['443'] }
        SharedQueues = @($sharedQueues.ToArray())
        IdentifiedBy = @($identifiedBy.ToArray())
    }
    Write-PiJson -Path (Join-Path $RunRoot 'device.json') -Object $device

    Write-PiLog ('Printer: {0} {1} (vendor {2}) at {3}{4}{5}' -f $manufacturer, $model, $vendor, $address, $sharePath, $usbId)
    Write-PiLog ('  IPP {0}, SNMP {1}, eSCL {2}, WSD scan {3}, multifunction {4}, command sets: {5}' -f [bool]$ippInfo, $snmpReach, $escl, $wsdScan, $isMfp, (@($cmds) -join ','))
    $devText = Get-PiPrinterText ([pscustomobject]@{ Manufacturer = $manufacturer; Vendor = $vendor; Model = $model; Connection = $conn; Address = $address; SharePath = $sharePath })
    if ($model) {
        Write-PiLog ('Found {0}.' -f $devText) -Level Ok -Show
        if ($isMfp) { Write-PiLog '  It can print and scan.' -Show } else { Write-PiLog '  It prints only (no scanner was found).' -Show }
    } else {
        Write-PiLog 'The printer model could not be read.' -Level Warn -Show
        Write-PiLog '  Only Windows built-in printing and a manual driver download can be offered.' -Level Warn -Show
    }
    if ($address -and -not $snmpReach -and -not $ippInfo -and -not (@($ports.Keys | Where-Object { $ports[$_] }).Count)) {
        Write-PiLog 'The printer did not answer on the network. Check that it is on and the address is right.' -Level Warn -Show
    }
    if ($conn -eq 'Usb' -and -not $usbId) { Write-PiLog 'The printer is not plugged in on USB yet. The install will ask you to plug it in.' -Show }
    Exit-Pi -Code Ok
} catch {
    Write-PiLog ('2-Identify failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'Could not identify the printer. The details are in the run log.'
}
