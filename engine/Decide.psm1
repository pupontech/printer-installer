# Decide.psm1 - Get-PiInstallPlan: the PURE decision function behind stage 4.
# Device + PC + Options + Policy in, plan object out. No I/O, no registry, no network, no clock
# (CreatedAt is passed in by the caller). Contract: ..\CONTRACTS.md (plan.json, policy.json).
# Self-contained on purpose (own tiny helpers) so a test can import just this file.
Set-StrictMode -Version 2.0

function DcProp {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [hashtable]) { if ($Object.ContainsKey($Name)) { return $Object[$Name] } else { return $Default } }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}

function DcArr {
    # Emits items one by one; call as @(DcArr $x).
    param($Value)
    if ($null -eq $Value) { return }
    foreach ($v in $Value) { $v }
}

function DcIndexOf {
    param($List, [string]$Name)
    $i = 0
    foreach ($x in @(DcArr $List)) { if ([string]$x -eq $Name) { return $i }; $i++ }
    return -1
}

function DcVendorName {
    param([string]$Vendor)
    switch -Regex ($Vendor) {
        '^(?i)hp$' { return 'HP' }
        '^(?i)(brother|canon|epson|kyocera)$' { return ($Vendor.Substring(0, 1).ToUpperInvariant() + $Vendor.Substring(1).ToLowerInvariant()) }
        '^(?i)(other)?$' { return '' }
    }
    return ($Vendor.Substring(0, 1).ToUpperInvariant() + $Vendor.Substring(1))
}

function DcDescribe {
    # Plain-English description of what an option is (same words as Get-PiMethodText in the Common module).
    param($Opt)
    switch ([string](DcProp $Opt 'Method' '')) {
        'SharedQueue'      { return 'connecting to the printer shared from the print server' }
        'VendorDriverOnly' { return "the manufacturer's driver for this model" }
        'VendorUniversal'  { return "the manufacturer's universal driver" }
        'Ipp'              { return "Windows' built-in driverless printing (IPP)" }
        'WindowsUpdate'    { return 'a driver from Windows Update' }
        'BuiltIn'          { return 'a driver that comes with Windows' }
        'VendorScanDriver' { return "the manufacturer's scan driver" }
        'DriverlessScan'   { return "Windows' built-in driverless scanning" }
        'VendorSuite'      { return "the manufacturer's full software package" }
        'StoreApp'         { return "the manufacturer's app from the Microsoft Store" }
    }
    return 'the selected method'
}

function Get-PiInstallPlan {
    param(
        [Parameter(Mandatory = $true)]$Device,
        [Parameter(Mandatory = $true)]$Pc,
        $Options = $null,
        [Parameter(Mandatory = $true)]$Policy,
        [string]$Prefer = '',
        [switch]$PrintOnly,
        [string]$CreatedAt = ''
    )

    # ---- inputs ------------------------------------------------------------------------------
    $optList = $Options
    if ($null -ne $Options -and -not ($Options -is [array]) -and $Options.PSObject.Properties['Options']) { $optList = $Options.PSObject.Properties['Options'].Value }
    $recs = New-Object System.Collections.ArrayList
    $idx = 0
    foreach ($o in @(DcArr $optList)) {
        [void]$recs.Add(@{ Opt = $o; Index = $idx; Verdict = ''; Rule = ''; Reason = ''; Id = [string](DcProp $o 'Id' ''); Track = [string](DcProp $o 'Track' 'Print') })
        $idx++
    }

    $rules = DcProp $Policy 'Rules'
    $printRank = @(DcArr (DcProp $Policy 'PrintRanking'))
    $scanRank = @(DcArr (DcProp $Policy 'ScanRanking'))
    $maxAttempts = [int](DcProp $Policy 'MaxAttempts' 4)
    if ($maxAttempts -lt 1) { $maxAttempts = 1 }

    $conn = [string](DcProp $Device 'Connection' 'Network')
    $isUsb = ($conn -eq 'Usb')
    $address = [string](DcProp $Device 'Address' '')
    $model = [string](DcProp $Device 'Model' '')
    $arch = [string](DcProp $Pc 'Architecture' 'x64')
    $wppOn = [bool](DcProp $Pc 'ProtectedPrintMode' $false)
    $isMfp = [bool](DcProp (DcProp $Device 'Scan') 'IsMultifunction' $false)
    $scanWanted = ($isMfp -and -not $PrintOnly)

    function Test-Rule { param([string]$Key) return [bool](DcProp $rules $Key $false) }
    function Set-Excluded { param($Rec, [string]$Rule, [string]$Reason) $Rec.Verdict = 'Excluded'; $Rec.Rule = $Rule; $Rec.Reason = $Reason }

    $vendorMethods = @('VendorDriverOnly', 'VendorUniversal', 'VendorScanDriver', 'VendorSuite', 'StoreApp')

    # ---- phase A: hard rules that depend only on the device and the PC ---------------------------
    foreach ($r in $recs) {
        $o = $r.Opt
        $method = [string](DcProp $o 'Method' '')
        $port = [string](DcProp $o 'Port' '')
        $pkg = DcProp $o 'Package'
        $archs = @(DcArr (DcProp $pkg 'Architectures') | ForEach-Object { [string]$_ })
        if ((Test-Rule 'NeverWsdPort') -and $port -eq 'Wsd') {
            Set-Excluded $r 'NeverWsdPort' 'WSD ports are never used here, because print jobs stall and programs freeze on them.'
        } elseif ((Test-Rule 'ProtectedPrintModeIppOnly') -and $wppOn -and $method -ne 'Ipp' -and $method -ne 'DriverlessScan') {
            Set-Excluded $r 'ProtectedPrintModeIppOnly' 'Windows protected print mode is on, and it only allows driverless printing (IPP) and driverless scanning.'
        } elseif ((Test-Rule 'UsbPlugAndPlay') -and $isUsb -and ($port -eq 'Ipp' -or $port -eq 'TcpIp' -or $port -eq 'Shared')) {
            Set-Excluded $r 'UsbPlugAndPlay' 'The printer is on USB, so network and shared-printer connections do not apply.'
        } elseif ((Test-Rule 'Arm64IppUnlessVendorArm64') -and $arch -eq 'ARM64' -and ($vendorMethods -contains $method) -and $archs.Count -gt 0 -and ($archs -notcontains 'ARM64')) {
            Set-Excluded $r 'Arm64IppUnlessVendorArm64' ("This PC is ARM64 and the manufacturer's package is only for " + ($archs -join '/') + '.')
        }
    }

    # ---- phase B: a print server already shares this printer ---------------------------------------
    $sharedWins = $false
    if (Test-Rule 'SharedQueueWins') {
        foreach ($r in $recs) {
            if ($r.Verdict -eq '' -and [string](DcProp $r.Opt 'Method' '') -eq 'SharedQueue' -and [bool](DcProp $r.Opt 'Available' $true)) { $sharedWins = $true }
        }
        if ($sharedWins) {
            foreach ($r in $recs) {
                if ($r.Verdict -ne '' -or -not [bool](DcProp $r.Opt 'Available' $true)) { continue }
                $m = [string](DcProp $r.Opt 'Method' '')
                if ($m -ne 'SharedQueue' -and ($r.Track -eq 'Print' -or $r.Track -eq 'Both')) {
                    Set-Excluded $r 'SharedQueueWins' 'A print server already shares this printer, so only the shared connection is tried.'
                }
            }
        }
    }

    # ---- phase C: availability ---------------------------------------------------------------------
    foreach ($r in $recs) {
        if ($r.Verdict -ne '') { continue }
        if (-not [bool](DcProp $r.Opt 'Available' $true)) {
            $r.Verdict = 'NotAvailable'
            $n = [string](DcProp $r.Opt 'Notes' '')
            if (-not $n) { $n = 'not usable here' }
            $r.Reason = 'Cannot be used here: ' + $n
        }
    }

    # ---- phase D: store app and suite ----------------------------------------------------------------
    foreach ($r in $recs) {
        if ($r.Verdict -ne '') { continue }
        if ([string](DcProp $r.Opt 'Method' '') -eq 'StoreApp' -and (Test-Rule 'StoreAppOnlyWhenRequired') -and -not [bool](DcProp $r.Opt 'RequiredByPrinter' $false)) {
            Set-Excluded $r 'StoreAppOnlyWhenRequired' 'A Store app is only used when the printer cannot work without it.'
        }
    }
    $live = @($recs | Where-Object { $_.Verdict -eq '' })
    $realScanDriver = @($live | Where-Object { [string](DcProp $_.Opt 'Method' '') -eq 'VendorScanDriver' -and [string](DcProp $_.Opt 'Source' '') -ne 'Handoff' })
    $driverless = @($live | Where-Object { [string](DcProp $_.Opt 'Method' '') -eq 'DriverlessScan' })
    $lighterPrint = @($live | Where-Object { $_.Track -eq 'Print' -and [string](DcProp $_.Opt 'Source' '') -ne 'Handoff' })
    $scanNeedsSuite = ($scanWanted -and $realScanDriver.Count -eq 0 -and $driverless.Count -eq 0)
    $printNeedsSuite = ($lighterPrint.Count -eq 0)
    $suiteAllowed = ($scanNeedsSuite -or $printNeedsSuite)
    foreach ($r in $live) {
        if ($r.Verdict -ne '') { continue }
        if ([string](DcProp $r.Opt 'Method' '') -eq 'VendorSuite' -and (Test-Rule 'SuiteOnlyWhenNeeded') -and -not $suiteAllowed) {
            Set-Excluded $r 'SuiteOnlyWhenNeeded' 'The full software package is only used when printing or scanning cannot be done any lighter way.'
        }
    }

    # ---- phase E: scan not wanted -------------------------------------------------------------------
    $scanNotNeeded = ''
    if (-not $isMfp) { $scanNotNeeded = 'This printer has no scanner.' }
    elseif ($PrintOnly) { $scanNotNeeded = 'Print only was requested.' }
    if (-not $scanWanted) {
        foreach ($r in $recs) {
            if ($r.Verdict -eq '' -and $r.Track -eq 'Scan') { Set-Excluded $r '' ('Scan is not needed: ' + $scanNotNeeded) }
        }
    }

    # ---- phase F: rank ---------------------------------------------------------------------------------
    $ippPos = DcIndexOf $printRank 'Ipp'
    if ($ippPos -lt 0) { $ippPos = $printRank.Count }
    $vsdPos = DcIndexOf $scanRank 'VendorScanDriver'
    if ($vsdPos -lt 0) { $vsdPos = 0 }
    $hasDriverlessScan = ($driverless.Count -gt 0)
    $srcOrder = @{ Catalog = 0; Live = 1; Handoff = 2; Builtin = 3 }

    function Get-Key {
        param($Rec, [string]$Which)
        $m = [string](DcProp $Rec.Opt 'Method' '')
        $src = [string](DcProp $Rec.Opt 'Source' '')
        if ($m -eq 'StoreApp') { return -2.0 }
        if ($m -eq 'VendorSuite') { return -1.0 }
        if ($Which -eq 'Print') {
            if ($src -eq 'Handoff') { return ($ippPos + 0.5) }
            $i = DcIndexOf $printRank $m
            if ($i -lt 0) { return 99.0 }
            return [double]$i
        }
        if ($src -eq 'Handoff') {
            if ($hasDriverlessScan) { return 98.0 }
            return ($vsdPos + 0.5)
        }
        $i = DcIndexOf $scanRank $m
        if ($i -lt 0) { return 99.0 }
        return [double]$i
    }

    function Get-Ranked {
        param($Candidates, [string]$Which)
        $rows = @()
        foreach ($r in $Candidates) {
            $so = 9
            $s = [string](DcProp $r.Opt 'Source' '')
            if ($srcOrder.ContainsKey($s)) { $so = $srcOrder[$s] }
            $rows += [pscustomobject]@{ Rec = $r; K1 = (Get-Key $r $Which); K2 = $so; K3 = $r.Index }
        }
        $sorted = @($rows | Sort-Object K1, K2, K3)
        if ($Prefer) {
            $first = @($sorted | Where-Object { [string](DcProp $_.Rec.Opt 'Method' '') -eq $Prefer })
            $rest = @($sorted | Where-Object { [string](DcProp $_.Rec.Opt 'Method' '') -ne $Prefer })
            $sorted = @($first) + @($rest)
        }
        foreach ($s in $sorted) { $s.Rec }
    }

    $cand = @($recs | Where-Object { $_.Verdict -eq '' })
    $printList = @(Get-Ranked @($cand | Where-Object { $_.Track -eq 'Print' -or $_.Track -eq 'Both' }) 'Print')
    $scanList = @()
    if ($scanWanted) { $scanList = @(Get-Ranked @($cand | Where-Object { $_.Track -eq 'Scan' -or $_.Track -eq 'Both' }) 'Scan') }
    $P = @($printList | ForEach-Object { $_.Id })
    $S = @($scanList | ForEach-Object { $_.Id })

    # ---- phase G: attempts -----------------------------------------------------------------------------
    $n = [Math]::Max($P.Count, $S.Count)
    if ($sharedWins) { $n = [Math]::Min($n, 1) }
    $n = [Math]::Min($n, $maxAttempts)
    $attempts = @()
    for ($i = 0; $i -lt $n; $i++) {
        $pi = ''; $si = ''
        if ($P.Count -gt 0) { if ($i -lt $P.Count) { $pi = $P[$i] } else { $pi = $P[$P.Count - 1] } }
        if ($S.Count -gt 0) { if ($i -lt $S.Count) { $si = $S[$i] } else { $si = $S[$S.Count - 1] } }
        $attempts += [pscustomobject]@{ Index = $i; Print = $pi; Scan = $si }
    }
    $tried = @{}
    foreach ($a in $attempts) { if ($a.Print) { $tried[$a.Print] = $true }; if ($a.Scan) { $tried[$a.Scan] = $true } }

    # ---- verdicts and reasons -----------------------------------------------------------------------------
    $printChosen = ''; if ($P.Count -gt 0) { $printChosen = $P[0] }
    $scanChosen = ''; if ($S.Count -gt 0) { $S0 = $S[0]; $scanChosen = $S0 }
    foreach ($r in $recs) {
        if ($r.Verdict -ne '') { continue }
        $desc = DcDescribe $r.Opt
        $inP = ($P -contains $r.Id); $inS = ($S -contains $r.Id)
        if (($inP -and $r.Id -eq $printChosen) -or ($inS -and $r.Id -eq $scanChosen)) {
            $r.Verdict = 'Chosen'
            $r.Reason = 'Best way to ' + $(if ($r.Track -eq 'Scan') { 'scan' } elseif ($r.Track -eq 'Both') { 'print and scan' } else { 'print' }) + ': ' + $desc + '.'
            if ([string](DcProp $r.Opt 'Source' '') -eq 'Handoff') { $r.Reason += " You download it from the manufacturer's website." }
        } elseif ($inP -or $inS) {
            $r.Verdict = 'Fallback'
            if ($tried.ContainsKey($r.Id)) { $r.Reason = 'Backup: ' + $desc + '. Used if the better choices fail.' }
            else { $r.Reason = 'Backup: ' + $desc + '. Not tried automatically (the limit is ' + $maxAttempts + ' tries).' }
        } else {
            $r.Verdict = 'Excluded'
            $r.Reason = 'Not needed.'
        }
    }
    if ($Prefer -and @($recs | Where-Object { [string](DcProp $_.Opt 'Method' '') -eq $Prefer -and $_.Verdict -eq 'Chosen' }).Count -gt 0) {
        foreach ($r in $recs) { if ($r.Verdict -eq 'Chosen' -and [string](DcProp $r.Opt 'Method' '') -eq $Prefer) { $r.Reason += ' (you asked for this one)' } }
    }

    $reasons = @()
    foreach ($r in $recs) {
        $reasons += [pscustomobject]@{ OptionId = $r.Id; Track = $r.Track; Verdict = $r.Verdict; Rule = $r.Rule; Reason = $r.Reason }
    }

    # ---- fallbacks lists ---------------------------------------------------------------------------------
    $printFallbacks = @(); if ($P.Count -gt 1) { $printFallbacks = @($P[1..($P.Count - 1)]) }
    $scanFallbacks = @(); if ($S.Count -gt 1) { $scanFallbacks = @($S[1..($S.Count - 1)]) }
    if ($scanWanted -and $S.Count -eq 0) { $scanNotNeeded = 'No usable scan method was found for this printer on this PC.' }

    # ---- user input ----------------------------------------------------------------------------------------
    $need = @()
    if ($isUsb -and -not [string](DcProp $Device 'UsbInstanceId' '')) {
        $need += [pscustomobject]@{ Kind = 'PlugInUsb'; Text = 'The printer is not on USB yet. You will be asked to plug it in and turn it on.'; OptionId = '' }
    }
    foreach ($q in @(DcArr (DcProp $Pc 'ExistingQueues'))) {
        $qh = [string](DcProp $q 'HostAddress' '')
        $qn = [string](DcProp $q 'Name' '')
        if (($address -and $qh -eq $address) -or ($model -and $qn -like ('*' + $model + '*'))) {
            $need += [pscustomobject]@{ Kind = 'ExistingQueue'; Text = ('A printer called "' + $qn + '" is already installed. You will be asked whether to keep it and add the new one, or replace it.'); OptionId = '' }
            break
        }
    }
    $chosenIds = @()
    foreach ($c in @($printChosen, $scanChosen)) { if ($c -and ($chosenIds -notcontains $c)) { $chosenIds += $c } }
    foreach ($cid in $chosenIds) {
        $r = @($recs | Where-Object { $_.Id -eq $cid })[0]
        if ([string](DcProp $r.Opt 'Source' '') -eq 'Handoff') {
            $vn = DcVendorName ([string](DcProp $r.Opt 'Vendor' ''))
            $what = 'driver'
            if ($r.Track -eq 'Scan') { $what = 'scan driver' } elseif ($r.Track -eq 'Both') { $what = 'software' }
            $who = "the manufacturer's"
            if ($vn) { $who = $vn + "'s" }
            $forModel = ''
            if ($model) { $forModel = ' for the ' + $model }
            $need += [pscustomobject]@{ Kind = 'ManualDownload'; Text = ('You will download ' + $who + ' ' + $what + $forModel + ' from their website and put it in a folder the install shows you.'); OptionId = $cid }
        }
        $pk = DcProp $r.Opt 'Package'
        if ($null -ne $pk -and $null -ne (DcProp $pk 'Silent') -and [bool](DcProp $pk 'Silent') -eq $false) {
            $need += [pscustomobject]@{ Kind = 'InteractiveInstaller'; Text = ('The installer for ' + (DcDescribe $r.Opt) + ' opens its own window. You will need to click through it.'); OptionId = $cid }
        }
    }

    # ---- queue name ------------------------------------------------------------------------------------------
    $fmt = [string](DcProp (DcProp $Policy 'Configure') 'QueueNameFormat' '{Manufacturer} {Model} ({Address})')
    $mfr = [string](DcProp $Device 'Manufacturer' '')
    $vend = [string](DcProp $Device 'Vendor' '')
    if (-not $mfr -and $vend -and $vend -ne 'other') { $mfr = $vend.Substring(0, 1).ToUpperInvariant() + $vend.Substring(1) }
    $qname = $fmt.Replace('{Manufacturer}', $mfr).Replace('{Vendor}', $mfr).Replace('{Model}', $model).Replace('{Address}', $address)
    $qname = $qname.Replace(' ()', '').Replace('()', '')
    $qname = ([regex]::Replace($qname, '\s{2,}', ' ')).Trim()

    # ---- options referenced by the attempts ----------------------------------------------------------------------
    $planOpts = @()
    $added = @{}
    foreach ($a in $attempts) {
        foreach ($oid in @($a.Print, $a.Scan)) {
            if ($oid -and -not $added.ContainsKey($oid)) {
                $added[$oid] = $true
                $planOpts += @($recs | Where-Object { $_.Id -eq $oid })[0].Opt
            }
        }
    }

    return [pscustomobject]@{
        SchemaVersion = 1
        CreatedAt = $CreatedAt
        Printer = [pscustomobject]@{
            Connection = $conn; Address = $address; SharePath = [string](DcProp $Device 'SharePath' '')
            Vendor = $vend; Model = $model
        }
        QueueName = $qname
        Print = [pscustomobject]@{ Chosen = $printChosen; Fallbacks = @($printFallbacks) }
        Scan = [pscustomobject]@{ Chosen = $scanChosen; Fallbacks = @($scanFallbacks); NotNeededReason = $(if ($scanChosen) { '' } else { $scanNotNeeded }) }
        Attempts = @($attempts)
        Reasons = @($reasons)
        UserInputNeeded = @($need)
        Options = @($planOpts)
    }
}

Export-ModuleMember -Function Get-PiInstallPlan
