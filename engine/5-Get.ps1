# 5-Get.ps1 - gets and checks the package(s) for one attempt. Changes nothing on the PC except files under
# the run folder (and, for a vendor self-extractor, running it with the catalog's extract-only switches AFTER
# its signature checked out). Writes get-attempt-<n>.json.  Contract: ..\CONTRACTS.md
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RunRoot,
    [Parameter(Mandatory = $true)][int]$Attempt,
    [string]$PackagePath = ''
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Install.Helpers.psm1') -Force -DisableNameChecking

function Get-PiRel {
    param([string]$Full)
    return $Full.Substring($script:RunRootFull.TrimEnd('\').Length + 1)
}

function Get-PiDownloadedFile {
    # HTTPS download to Dir. Returns @{ Ok; File; Reason }. The final address (after redirects) must also be allowed.
    param([string]$Url, [string]$Dir, [string]$Vendor, $Policy, [string]$FileName)
    $r = @{ Ok = $false; File = ''; Reason = '' }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $leaf = $FileName
        if (-not $leaf) {
            $u = [Uri]$Url
            $leaf = [IO.Path]::GetFileName($u.AbsolutePath)
            if (-not $leaf) { $leaf = 'package.bin' }
        }
        $leaf = ($leaf -replace '[\\/:*?"<>|]', '_')
        $dest = Join-Path $Dir $leaf
        $resp = Invoke-WebRequest -Uri $Url -OutFile $dest -UseBasicParsing -PassThru -TimeoutSec 600
        $final = ''
        try { $final = [string]$resp.BaseResponse.ResponseUri.AbsoluteUri } catch { }
        if ($final -and -not (Test-PiAllowedUrl -Url $final -Vendor $Vendor -Policy $Policy)) {
            Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
            $r.Reason = 'the download was redirected to a site that is not allowed: ' + $final
            return $r
        }
        $r.Ok = $true; $r.File = $dest
    } catch { $r.Reason = $_.Exception.Message }
    return $r
}

function Copy-PiPackageIn {
    param([string]$Source, [string]$Dir)
    if (Test-Path -LiteralPath $Source -PathType Container) {
        Copy-Item -Path (Join-Path $Source '*') -Destination $Dir -Recurse -Force
    } else {
        Copy-Item -LiteralPath $Source -Destination $Dir -Force
    }
}

function Get-PiNewestFile {
    param([string]$Dir, [string[]]$Extensions = @())
    $files = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue)
    if ($Extensions.Count -gt 0) { $files = @($files | Where-Object { $Extensions -contains $_.Extension.ToLowerInvariant() }) }
    if ($files.Count -eq 0) { return $null }
    return ($files | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
}

function Invoke-PiOptionGet {
    # Returns the entry hashtable for get-attempt-<n>.json; sets $script:NeedsInput when the technician said S.
    param($Opt, $Plan, $Pc, $Policy, [string]$Vendor)
    $id = [string](Get-PiProp $Opt 'Id' '')
    $pkg = Get-PiProp $Opt 'Package'
    $itype = [string](Get-PiProp $pkg 'InstallerType' 'None')
    $method = [string](Get-PiProp $Opt 'Method' '')
    $entry = [ordered]@{ OptionId = $id; Track = [string](Get-PiProp $Opt 'Track' ''); Ok = $false; Reason = ''; Source = 'None'
        InstallerType = $itype; Root = ''; File = ''; Signer = ''; Infs = @(); PrintInf = ''; ScanInf = ''; DriverName = '' }
    if ($itype -eq 'None' -or [string](Get-PiProp $Opt 'Source' '') -eq 'Builtin' -or
        @('DriverlessScan', 'WindowsUpdate', 'BuiltIn', 'Ipp', 'SharedQueue') -contains $method) {
        $entry.Ok = $true; $entry.Reason = 'built into Windows; nothing to download'
        return $entry
    }
    if ($itype -eq 'StoreApp') { $entry.Reason = 'Store apps are not installed by this tool'; return $entry }

    $relDir = 'package\attempt-{0}\{1}' -f $Attempt, ($id -replace '[^A-Za-z0-9._-]', '_')
    $dir = Join-Path $script:RunRootFull $relDir
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $entry.Root = $relDir
    $extra = @(ConvertTo-PiArray (Get-PiProp $pkg 'Signers'))
    $arch = [string](Get-PiProp $Pc 'Architecture' 'x64')
    $have = $false

    if ($PackagePath) {
        Copy-PiPackageIn -Source $PackagePath -Dir $dir
        $entry.Source = 'PackagePath'; $have = $true
        Write-PiLog ("using the package you supplied for {0}" -f $id) -Show
    } else {
        $url = [string](Get-PiProp $pkg 'Url' '')
        if ($url -and [string](Get-PiProp $Opt 'Source' '') -ne 'Handoff') {
            if (Test-PiAllowedUrl -Url $url -Vendor $Vendor -Policy $Policy) {
                Write-PiLog ("downloading {0}" -f $url) -Show
                $d = Get-PiDownloadedFile -Url $url -Dir $dir -Vendor $Vendor -Policy $Policy -FileName ([string](Get-PiProp $pkg 'FileName' ''))
                if ($d.Ok) { $entry.Source = 'Download'; $have = $true } else { Write-PiLog ("download failed: {0}" -f $d.Reason) -Level Warn -Show }
            } else {
                Write-PiLog ("the address {0} is not on the allowed list for {1}; not downloading it" -f $url, $Vendor) -Level Warn -Show
            }
        }
        if (-not $have) {
            $support = [string](Get-PiProp $pkg 'SupportUrl' '')
            Write-PiLog 'This package has to be downloaded by hand (or a filter blocked the download).' -Show
            if ($support) { Write-PiLog ('Vendor page : ' + $support) -Show }
            Write-PiLog ('Put the file in this folder: ' + $dir) -Show
            if ($support -match '^https://') { try { Start-Process -FilePath $support } catch { } }
            $a = Read-PiAnswer -Question 'Put the downloaded file in the folder shown above, then press Enter (S to stop): '
            if ($a -ieq 'S') { $script:NeedsInput = $true; $entry.Reason = 'stopped at the manual download prompt'; return $entry }
            $entry.Source = 'Manual'
            if ($null -eq (Get-PiNewestFile -Dir $dir)) { $entry.Reason = 'no file was found in ' + $dir; return $entry }
        }
    }

    # ----- inspect -----
    $leafFilter = [string](Get-PiProp $pkg 'FileName' '')
    if ($itype -eq 'Exe' -or $itype -eq 'Msi') {
        $cand = Get-PiNewestFile -Dir $dir -Extensions @('.exe', '.msi')
        if ($null -eq $cand) {
            $zip = Get-PiNewestFile -Dir $dir -Extensions @('.zip')
            if ($null -ne $zip) {
                try { [void](Expand-PiZipSafe -Zip $zip.FullName -Dest (Join-Path $dir '_unzipped')) } catch { $entry.Reason = 'could not unpack the archive: ' + $_.Exception.Message; return $entry }
                $cand = Get-PiNewestFile -Dir (Join-Path $dir '_unzipped') -Extensions @('.exe', '.msi')
            }
        }
        if ($leafFilter) { $named = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter $leafFilter -ErrorAction SilentlyContinue | Select-Object -First 1); if ($named.Count -gt 0) { $cand = $named[0] } }
        if ($null -eq $cand) { $entry.Reason = 'no installer (.exe or .msi) in the package'; return $entry }
        $sig = Test-PiVendorSignature -Path $cand.FullName -Vendor $Vendor -ExtraSigners $extra -Policy $Policy
        $entry.Signer = [string]$sig.Signer
        if (-not $sig.Ok) { $entry.Reason = 'signature check failed: ' + $sig.Reason; Write-PiLog ('REFUSED ' + $cand.Name + ': ' + $entry.Reason) -Level Error -Show; return $entry }
        $entry.File = Get-PiRel $cand.FullName
        $entry.Ok = $true; $entry.Reason = $sig.Reason
        Write-PiLog ("{0}: {1}" -f $cand.Name, $sig.Reason) -Level Ok -Show
        return $entry
    }

    # Inf / Zip: need INF files; unpack whatever holds them.
    $infRoot = $dir
    if (@(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.inf' -ErrorAction SilentlyContinue).Count -eq 0) {
        $zip = Get-PiNewestFile -Dir $dir -Extensions @('.zip')
        $exe = Get-PiNewestFile -Dir $dir -Extensions @('.exe')
        $out = Join-Path $dir '_extracted'
        if ($null -ne $zip) {
            try { [void](Expand-PiZipSafe -Zip $zip.FullName -Dest $out) } catch { $entry.Reason = 'could not unpack the archive: ' + $_.Exception.Message; return $entry }
        } elseif ($null -ne $exe) {
            $sig = Test-PiVendorSignature -Path $exe.FullName -Vendor $Vendor -ExtraSigners $extra -Policy $Policy
            $entry.Signer = [string]$sig.Signer
            if (-not $sig.Ok) { $entry.Reason = 'signature check failed: ' + $sig.Reason; Write-PiLog ('REFUSED ' + $exe.Name + ': ' + $entry.Reason) -Level Error -Show; return $entry }
            New-Item -ItemType Directory -Path $out -Force | Out-Null
            $sz = Get-PiSevenZip
            $extractArgs = [string](Get-PiProp $pkg 'ExtractArgs' '')
            if ($sz) {
                Write-PiLog ('unpacking {0} with 7-Zip' -f $exe.Name) -Show
                $p = Start-Process -FilePath $sz -ArgumentList ('x -y "-o{0}" "{1}"' -f $out, $exe.FullName) -Wait -PassThru -WindowStyle Hidden
                if ($p.ExitCode -ne 0) { Write-PiLog ('7-Zip exit code ' + $p.ExitCode) -Level Warn -Show }
            }
            if (@(Get-ChildItem -LiteralPath $out -Recurse -File -Filter '*.inf' -ErrorAction SilentlyContinue).Count -eq 0 -and $extractArgs) {
                Write-PiLog ('unpacking {0} with its own extract-only switches (signature verified)' -f $exe.Name) -Show
                $p = Start-Process -FilePath $exe.FullName -ArgumentList ($extractArgs.Replace('{Dir}', $out)) -Wait -PassThru -WindowStyle Hidden
                if ($p.ExitCode -ne 0) { Write-PiLog ('extract exit code ' + $p.ExitCode) -Level Warn -Show }
            }
        } else { $entry.Reason = 'no .zip, .exe or .inf in the package'; return $entry }
        $infRoot = $out
    }
    if (@(Get-ChildItem -LiteralPath $infRoot -Recurse -File -Filter '*.inf' -ErrorAction SilentlyContinue).Count -eq 0) {
        $entry.Reason = 'no driver (.inf) files could be unpacked from the package'; return $entry
    }
    $track = [string](Get-PiProp $Opt 'Track' 'Print')
    $driverName = [string](Get-PiProp $pkg 'DriverName' ''); $hint = [string](Get-PiProp $pkg 'InfHint' '')
    $infs = @()
    if ($track -eq 'Print' -or $track -eq 'Both') {
        $c = @(Find-PiPackageInfs -Root $infRoot -Class Printer -DriverName $driverName -InfHint $hint -Arch $arch)
        if ($c.Count -eq 0) { $entry.Reason = ("no printer INF for '{0}' ({1}) in the package" -f $driverName, $arch); return $entry }
        $best = $c[0]
        $sig = Test-PiCatalogSignature -InfPath $best.Path -Catalogs $best.Catalogs -Vendor $Vendor -ExtraSigners $extra -Root $infRoot -Policy $Policy
        $infs += [ordered]@{ Path = (Get-PiRel $best.Path); Class = 'Printer'; Model = $best.Model; Arch = @($best.Archs); SignatureOk = [bool]$sig.Ok; Signer = [string]$sig.Signer; Reason = [string]$sig.Reason }
        if (-not $sig.Ok) { $entry.Infs = @($infs); $entry.Signer = [string]$sig.Signer; $entry.Reason = 'signature check failed: ' + $sig.Reason; Write-PiLog ('REFUSED ' + (Split-Path -Leaf $best.Path) + ': ' + $entry.Reason) -Level Error -Show; return $entry }
        $entry.PrintInf = Get-PiRel $best.Path; $entry.DriverName = [string]$best.Model; $entry.Signer = [string]$sig.Signer
        Write-PiLog ("printer driver {0}: {1}" -f (Split-Path -Leaf $best.Path), $sig.Reason) -Level Ok -Show
    }
    if ($track -eq 'Scan' -or $track -eq 'Both') {
        $c = @(Find-PiPackageInfs -Root $infRoot -Class Image -DriverName $driverName -InfHint $hint -Arch $arch)
        if ($c.Count -eq 0) { $entry.Infs = @($infs); $entry.Reason = ("no scanner INF for '{0}' in the package" -f $driverName); return $entry }
        $best = $c[0]
        $sig = Test-PiCatalogSignature -InfPath $best.Path -Catalogs $best.Catalogs -Vendor $Vendor -ExtraSigners $extra -Root $infRoot -Policy $Policy
        $infs += [ordered]@{ Path = (Get-PiRel $best.Path); Class = 'Image'; Model = $best.Model; Arch = @($best.Archs); SignatureOk = [bool]$sig.Ok; Signer = [string]$sig.Signer; Reason = [string]$sig.Reason }
        if (-not $sig.Ok) { $entry.Infs = @($infs); $entry.Reason = 'signature check failed: ' + $sig.Reason; Write-PiLog ('REFUSED ' + (Split-Path -Leaf $best.Path) + ': ' + $entry.Reason) -Level Error -Show; return $entry }
        $entry.ScanInf = Get-PiRel $best.Path
        Write-PiLog ("scanner driver {0}: {1}" -f (Split-Path -Leaf $best.Path), $sig.Reason) -Level Ok -Show
    }
    $entry.Infs = @($infs)
    $entry.Ok = $true; $entry.Reason = 'driver files found and signed'
    return $entry
}

try {
    $script:RunRootFull = Initialize-PiRun -RunRoot $RunRoot -Stage ('5-Get attempt ' + $Attempt)
    $script:NeedsInput = $false
    $plan = Read-PiJson -Path (Join-Path $script:RunRootFull 'plan.json')
    $pc = Read-PiJson -Path (Join-Path $script:RunRootFull 'pc.json')
    if ($null -eq $plan) { Exit-Pi -Code BadInput -Message 'plan.json is missing or not valid' }
    $policy = Get-PiPolicy
    $att = Get-PiPlanAttempt $plan $Attempt
    if ($null -eq $att) { Exit-Pi -Code BadInput -Message ("plan.json has no attempt {0}" -f $Attempt) }
    if ($PackagePath -and -not (Test-Path -LiteralPath $PackagePath)) { Exit-Pi -Code BadInput -Message ("-PackagePath not found: {0}" -f $PackagePath) }
    $vendor = [string](Get-PiProp (Get-PiProp $plan 'Printer') 'Vendor' '')

    $ids = @()
    foreach ($k in @('Print', 'Scan')) { $v = [string](Get-PiProp $att $k ''); if ($v -and $ids -notcontains $v) { $ids += $v } }
    $entries = @(); $allOk = $true; $firstFail = ''
    foreach ($id in $ids) {
        $opt = Get-PiPlanOption $plan $id
        if ($null -eq $opt) { $entries += [ordered]@{ OptionId = $id; Ok = $false; Reason = 'option not in plan.json' }; $allOk = $false; $firstFail = 'option not in plan.json'; break }
        $e = Invoke-PiOptionGet -Opt $opt -Plan $plan -Pc $pc -Policy $policy -Vendor $vendor
        $entries += $e
        if ($script:NeedsInput) { $allOk = $false; break }
        if (-not $e.Ok) { $allOk = $false; $firstFail = ('{0}: {1}' -f $id, $e.Reason); break }
    }
    Write-PiJson -Path (Join-Path $script:RunRootFull ('get-attempt-{0}.json' -f $Attempt)) -Object ([pscustomobject]@{
            SchemaVersion = 1; Attempt = $Attempt; Ok = $allOk; Reason = $firstFail; Options = @($entries) })
    if ($script:NeedsInput) { Exit-Pi -Code NeedsInput -Message 'Stopped at the download prompt.' }
    if (-not $allOk) { Exit-Pi -Code Error -Message ('This attempt cannot continue: ' + $firstFail) }
    Exit-Pi -Code Ok -Message 'Package(s) ready.'
} catch {
    Exit-Pi -Code Error -Message ('5-Get failed: ' + $_.Exception.Message)
}
