# 3-Options.ps1 - stage 3: list every way this printer can be installed on this PC, for print and for scan.
# Reads device.json + pc.json (+ catalog\<vendor>.json, providers\<vendor>.ps1), writes options.json.
# Changes nothing on the PC. Contract: ..\CONTRACTS.md (options.json, Providers, Catalog).
[CmdletBinding()]
param(
    [string]$RunRoot = '',
    [switch]$NoLive
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking

if (-not $RunRoot) { Exit-Pi -Code BadInput -Message 'The installer was started without a run folder.' }
$RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage '3-Options'

# Fallback support pages, used only when the vendor has no catalog file or no SupportUrlTemplate.
$script:DefaultSupportUrl = @{
    hp      = 'https://support.hp.com/us-en/drivers/printers'
    brother = 'https://support.brother.com/g/b/productsearch.aspx?c=us&lang=en&q={Model}'
    canon   = 'https://www.usa.canon.com/support'
    epson   = 'https://epson.com/Support/sc/'
    kyocera = 'https://www.kyoceradocumentsolutions.us/en/support/downloads.html'
}

function ConvertTo-Slug {
    param([string]$Text)
    return (([regex]::Replace($Text.ToLowerInvariant(), '[^a-z0-9]+', '-')).Trim('-'))
}

function New-Package {
    param([string]$Url = '', [string]$SupportUrl = '', [string]$FileName = '', [string]$Kind = '', [string[]]$Signers = @(),
          [bool]$Silent = $true, [string]$SilentArgs = '', [string]$InstallerType = 'None', [string]$InfHint = '',
          [string]$DriverName = '', [string[]]$Architectures = @())
    return [pscustomobject]@{
        Url = $Url; SupportUrl = $SupportUrl; FileName = $FileName; Kind = $Kind; Signers = @($Signers); Silent = $Silent
        SilentArgs = $SilentArgs; InstallerType = $InstallerType; InfHint = $InfHint; DriverName = $DriverName; Architectures = @($Architectures)
    }
}

function New-Option {
    # RequiredByPrinter (extra field, not in the contract's example): true when the printer cannot be used without
    # this option (a Store-app-only printer). Decide's StoreAppOnlyWhenRequired rule reads it.
    param([string]$Id, [string]$Track, [string]$Method, [string]$Vendor, [string]$Source, [string]$Port,
          [bool]$Available, [string]$Notes, $Package, [bool]$RequiredByPrinter = $false)
    return [pscustomobject]@{
        Id = $Id; Track = $Track; Method = $Method; Vendor = $Vendor; Source = $Source; Port = $Port
        Available = $Available; Notes = $Notes; RequiredByPrinter = $RequiredByPrinter; Package = $Package
    }
}

function Get-VendorPort {
    param($Device)
    if ((Get-PiProp $Device 'Connection' '') -eq 'Usb') { return 'Usb' }
    return 'TcpIp'
}

function Expand-Model {
    param([string]$Text, [string]$Model)
    if (-not $Text) { return '' }
    return $Text.Replace('{Model}', [Uri]::EscapeDataString($Model))
}

try {
    $device = Read-PiJson -Path (Join-Path $RunRoot 'device.json')
    $pc = Read-PiJson -Path (Join-Path $RunRoot 'pc.json')
    if ($null -eq $device -or $null -eq $pc) { Exit-Pi -Code BadInput -Message 'The printer has not been identified yet. Run the printer check first.' }
    $policy = Get-PiPolicy

    $vendor = [string](Get-PiProp $device 'Vendor' 'other')
    $model = [string](Get-PiProp $device 'Model' '')
    $conn = [string](Get-PiProp $device 'Connection' 'Network')
    $arch = [string](Get-PiProp $pc 'Architecture' 'x64')
    $cmds = @(ConvertTo-PiArray (Get-PiProp $device 'CommandSets')) | ForEach-Object { ([string]$_).ToUpperInvariant() }
    $cmds = @($cmds)
    $ipp = Get-PiProp $device 'Ipp'
    $scan = Get-PiProp $device 'Scan'
    $ports = Get-PiProp $device 'PortsOpen'
    $isMfp = [bool](Get-PiProp $scan 'IsMultifunction' $false)
    $vendorName = Get-PiVendorName $vendor
    if (-not $vendorName) { $vendorName = 'the manufacturer' }
    $vport = Get-VendorPort $device
    $options = New-Object System.Collections.ArrayList

    # ---- 1. curated catalog --------------------------------------------------------------------
    $catalog = $null
    $supportTemplate = ''
    if ($vendor -ne 'other') {
        $catPath = Join-Path (Join-Path (Get-PiToolRoot) 'catalog') ($vendor + '.json')
        $catalog = Read-PiJson -Path $catPath
        if ($null -eq $catalog) { Write-PiLog ('No catalog for {0} ({1}); continuing without it.' -f $vendor, $catPath) -Level Warn }
    }
    if ($catalog) {
        $supportTemplate = [string](Get-PiProp $catalog 'SupportUrlTemplate' '')
        foreach ($pk in @(ConvertTo-PiArray (Get-PiProp $catalog 'Packages'))) {
            $matched = $false
            foreach ($pat in @(ConvertTo-PiArray (Get-PiProp $pk 'ModelPatterns'))) {
                try { if ($model -and [regex]::IsMatch($model, [string]$pat, 'IgnoreCase')) { $matched = $true; break } } catch { Write-PiLog ('Bad ModelPattern in catalog: {0}' -f $pat) -Level Warn }
            }
            if (-not $matched) { continue }
            $need = [string](Get-PiProp $pk 'RequiresCommandSet' '')
            if ($need -and $cmds.Count -gt 0 -and ($cmds -notcontains $need.ToUpperInvariant())) { continue }
            $archs = @(ConvertTo-PiArray (Get-PiProp $pk 'Architectures') | ForEach-Object { [string]$_ })
            $avail = $true; $notes = [string](Get-PiProp $pk 'Notes' '')
            # An ARM64 PC with an x64-only package stays listed: Decide excludes it with a written reason.
            if ($archs.Count -gt 0 -and ($archs -notcontains $arch) -and $arch -ne 'ARM64') {
                $avail = $false
                $notes = (($notes + ' This package is for ' + ($archs -join '/') + ', this PC is ' + $arch + '.').Trim())
            }
            $track = [string](Get-PiProp $pk 'Track' 'Print')
            $method = [string](Get-PiProp $pk 'Method' '')
            $port = $vport
            if ($track -eq 'Scan') { $port = 'None' }
            $support = Expand-Model ([string](Get-PiProp $pk 'SupportUrl' '')) $model
            if (-not $support) { $support = Expand-Model $supportTemplate $model }
            $pkg = New-Package -Url (Expand-Model ([string](Get-PiProp $pk 'Url' '')) $model) -SupportUrl $support `
                -FileName ([string](Get-PiProp $pk 'FileName' '')) -Kind ([string](Get-PiProp $pk 'Kind' '')) `
                -Signers @(ConvertTo-PiArray (Get-PiProp $pk 'Signers') | ForEach-Object { [string]$_ }) `
                -Silent ([bool](Get-PiProp $pk 'Silent' $true)) -SilentArgs ([string](Get-PiProp $pk 'SilentArgs' '')) `
                -InstallerType ([string](Get-PiProp $pk 'InstallerType' 'Auto')) -InfHint ([string](Get-PiProp $pk 'InfHint' '')) `
                -DriverName ([string](Get-PiProp $pk 'DriverName' '')) -Architectures $archs
            [void]$options.Add((New-Option -Id ([string](Get-PiProp $pk 'Id' (ConvertTo-Slug ($vendor + '-' + $method + '-' + $model)))) -Track $track -Method $method `
                -Vendor $vendor -Source 'Catalog' -Port $port -Available $avail -Notes $notes -Package $pkg `
                -RequiredByPrinter ([bool](Get-PiProp $pk 'RequiredByPrinter' $false))))
        }
        Write-PiLog ('Catalog: {0} option(s) match {1}.' -f $options.Count, $model)
    }

    # ---- 2. live vendor lookup -----------------------------------------------------------------
    if (-not $NoLive -and $vendor -ne 'other') {
        $prov = Join-Path (Join-Path (Get-PiToolRoot) 'providers') ($vendor + '.ps1')
        if (Test-Path -LiteralPath $prov) {
            Write-PiLog ('Checking {0}''s website for drivers...' -f $vendorName) -Show
            $job = $null
            try {
                $job = Start-Job -ScriptBlock {
                    param($ProviderFile, $Dev, $PcObj, $Pol)
                    Set-StrictMode -Version 2.0
                    . $ProviderFile
                    Get-PiVendorLiveOptions -Device $Dev -Pc $PcObj -Policy $Pol
                } -ArgumentList $prov, $device, $pc, $policy
                if (Wait-Job -Job $job -Timeout 30) {
                    $live = @(Receive-Job -Job $job -ErrorAction Stop)
                    foreach ($o in $live) {
                        if ($null -eq $o) { continue }
                        if ($null -eq (Get-PiProp $o 'Id') -or $null -eq (Get-PiProp $o 'Method')) { continue }
                        [void]$options.Add($o)
                    }
                    Write-PiLog ('Live lookup returned {0} option(s).' -f $live.Count)
                } else {
                    Write-PiLog ('{0}''s website did not answer in time. Skipping it.' -f $vendorName) -Level Warn -Show
                    Write-PiLog 'Live lookup took longer than 30 seconds and was skipped.' -Level Warn
                }
            } catch {
                Write-PiLog ('Could not check {0}''s website. Skipping it.' -f $vendorName) -Level Warn -Show
                Write-PiLog ('Live lookup failed and was skipped: ' + $_.Exception.Message) -Level Warn
            } finally {
                if ($job) { Stop-Job -Job $job -ErrorAction SilentlyContinue; Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
            }
        } else {
            Write-PiLog ('No provider for {0}; skipping live lookup.' -f $vendor)
        }
    }

    # ---- 3. Windows built-in options -----------------------------------------------------------
    $isUsb = ($conn -eq 'Usb')
    $ippUp = ([bool](Get-PiProp $ipp 'Reachable' $false)) -or ([bool](Get-PiProp $ports '631' $false))
    $ippNotes = ''
    if ($isUsb) { $ippUp = $false; $ippNotes = 'USB printer: no network address to print to.' }
    elseif (-not $ippUp) { $ippNotes = 'The printer did not answer IPP (port 631).' }
    [void]$options.Add((New-Option -Id 'ipp' -Track 'Print' -Method 'Ipp' -Vendor $vendor -Source 'Builtin' -Port 'Ipp' -Available $ippUp -Notes $ippNotes `
        -Package (New-Package -Kind 'ClassDriver' -InstallerType 'None' -DriverName 'Microsoft IPP Class Driver')))

    $scanOk = ([bool](Get-PiProp $scan 'Escl' $false)) -or ([bool](Get-PiProp $scan 'WsdScan' $false))
    $scanNotes = ''
    if (-not $scanOk) { $scanNotes = 'No eSCL or WSD scan service was found on the printer.' }
    [void]$options.Add((New-Option -Id 'driverless-scan' -Track 'Scan' -Method 'DriverlessScan' -Vendor $vendor -Source 'Builtin' -Port 'None' -Available $scanOk -Notes $scanNotes `
        -Package (New-Package -Kind 'Driverless' -InstallerType 'None')))

    $hasPcl = ($cmds -contains 'PCL') -or ($cmds -contains 'PCLXL') -or ($cmds -contains 'PCL6')
    $hasPs = ($cmds -contains 'POSTSCRIPT') -or ($cmds -contains 'PS')
    $bport = $vport
    [void]$options.Add((New-Option -Id 'builtin-pcl6' -Track 'Print' -Method 'BuiltIn' -Vendor $vendor -Source 'Builtin' -Port $bport -Available $hasPcl `
        -Notes $(if ($hasPcl) { '' } else { 'The printer does not report PCL.' }) `
        -Package (New-Package -Kind 'ClassDriver' -InstallerType 'None' -DriverName 'Microsoft PCL6 Class Driver')))
    [void]$options.Add((New-Option -Id 'builtin-ps' -Track 'Print' -Method 'BuiltIn' -Vendor $vendor -Source 'Builtin' -Port $bport -Available $hasPs `
        -Notes $(if ($hasPs) { '' } else { 'The printer does not report PostScript.' }) `
        -Package (New-Package -Kind 'ClassDriver' -InstallerType 'None' -DriverName 'Microsoft PS Class Driver')))

    # Windows Update: not automated. Add-Printer -DriverName only sees drivers already in the driver store, and the
    # Windows Update driver download for printers has no documented non-interactive interface, so it is listed as unavailable.
    [void]$options.Add((New-Option -Id 'windowsupdate' -Track 'Print' -Method 'WindowsUpdate' -Vendor $vendor -Source 'Builtin' -Port $vport -Available $false `
        -Notes 'Not automated yet: Windows Update has no reliable non-interactive way to fetch a printer driver.' `
        -Package (New-Package -Kind 'WindowsUpdate' -InstallerType 'None')))

    foreach ($sq in @(ConvertTo-PiArray (Get-PiProp $device 'SharedQueues'))) {
        [void]$options.Add((New-Option -Id ('shared-' + (ConvertTo-Slug ([string]$sq))) -Track 'Print' -Method 'SharedQueue' -Vendor $vendor -Source 'Builtin' -Port 'Shared' -Available $true `
            -Notes ('Connect to ' + $sq + '; the driver comes from the print server.') `
            -Package (New-Package -Kind 'SharedQueue' -InstallerType 'None' -DriverName '' -SupportUrl ([string]$sq))))
    }

    # ---- 4. hand-off options (the technician downloads the file) -------------------------------
    if ($vendor -ne 'other') {
        $tmpl = $supportTemplate
        if (-not $tmpl -and $script:DefaultSupportUrl.ContainsKey($vendor)) { $tmpl = $script:DefaultSupportUrl[$vendor] }
        $support = Expand-Model $tmpl $model
        $slug = ConvertTo-Slug $model
        if (-not $slug) { $slug = 'model' }
        [void]$options.Add((New-Option -Id ('{0}-handoff-print-{1}' -f $vendor, $slug) -Track 'Print' -Method 'VendorDriverOnly' -Vendor $vendor -Source 'Handoff' -Port $vport -Available $true `
            -Notes 'The technician downloads the driver for this model from the support page and drops the file in the run folder.' `
            -Package (New-Package -SupportUrl $support -Kind 'DriverOnly' -InstallerType 'Auto')))
        if ($isMfp) {
            [void]$options.Add((New-Option -Id ('{0}-handoff-scan-{1}' -f $vendor, $slug) -Track 'Scan' -Method 'VendorScanDriver' -Vendor $vendor -Source 'Handoff' -Port 'None' -Available $true `
                -Notes 'The technician downloads the scan driver for this model from the support page and drops the file in the run folder.' `
                -Package (New-Package -SupportUrl $support -Kind 'ScanDriver' -InstallerType 'Auto')))
        }
    }

    # ---- unique, stable ids ----------------------------------------------------------------------
    $seen = @{}
    $final = @()
    foreach ($o in $options) {
        $id = [string](Get-PiProp $o 'Id')
        if ($seen.ContainsKey($id)) {
            $seen[$id]++
            $new = '{0}-{1}' -f $id, $seen[$id]
            if ($o -is [hashtable]) { $o['Id'] = $new } else { $o.Id = $new }
        } else { $seen[$id] = 1 }
        $final += $o
    }

    Write-PiJson -Path (Join-Path $RunRoot 'options.json') -Object ([pscustomobject]@{ SchemaVersion = 1; Options = @($final) })
    Write-PiLog ('{0} option(s) written to options.json:' -f $final.Count)
    $shown = @{}
    $usable = New-Object System.Collections.ArrayList
    foreach ($o in $final) {
        $a = 'available'
        if (-not [bool](Get-PiProp $o 'Available' $true)) { $a = 'not available' }
        Write-PiLog ('  {0,-6} {1,-18} {2,-8} {3} ({4}) {5}' -f (Get-PiProp $o 'Track'), (Get-PiProp $o 'Method'), (Get-PiProp $o 'Source'), (Get-PiProp $o 'Id'), $a, (Get-PiProp $o 'Notes' ''))
        if ([bool](Get-PiProp $o 'Available' $true)) {
            $what = switch ([string](Get-PiProp $o 'Track' 'Print')) { 'Scan' { 'Scan' } 'Both' { 'Print and scan' } default { 'Print' } }
            $line = ('  {0}: {1}' -f $what, (Get-PiOptionText $o))
            if (-not $shown.ContainsKey($line)) { $shown[$line] = $true; [void]$usable.Add($line) }
        }
    }
    if ($usable.Count -gt 0) {
        Write-PiLog ('Ways to install this printer on this PC ({0}):' -f $usable.Count) -Level Ok -Show
        foreach ($l in $usable) { Write-Host $l }
    } else {
        Write-PiLog 'No way to install this printer on this PC was found.' -Level Warn -Show
    }
    Exit-Pi -Code Ok
} catch {
    Write-PiLog ('3-Options failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'Could not work out the ways to install this printer. The details are in the run log.'
}
