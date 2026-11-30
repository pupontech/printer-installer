# providers\epson.ps1 - live lookup on Epson's US support site (Source = 'Live').
# Contract: ..\CONTRACTS.md "Providers". PowerShell 5.1, pure ASCII, no BOM.
#
# Endpoint, checked 2026-11-30 against ET-4850:
#   https://epson.com/support/<model lower case, no punctuation>   (e.g. /support/et4850) redirects to the
#   model's support page, whose schema.org JSON-LD carries
#   {"@type":"SoftwareApplication","name":"Drivers and Utilities Combo Package Installer",
#    "downloadUrl":"https://ftp.epson.com/drivers/ET4850_Lite_NA.exe"}
#   Only .exe / .zip entries are returned (the .dmg ones are Mac). The page lists the Windows combo package;
#   Epson does not publish silent switches for it, so Silent = false (its window opens). Epson ARM64 packages
#   were not found, so an ARM64 PC returns nothing. Not every model slug resolves (then nothing is returned).
#   Never throws; 15 s budget.

function Get-PiVendorLiveOptions {
    param([Parameter(Mandatory = $true)]$Device, [Parameter(Mandatory = $true)]$Pc, [Parameter(Mandatory = $true)]$Policy)
    try {
        $vendor = 'epson'
        if ([string](Get-PiProp $Device 'Vendor' '') -ne $vendor) { return @() }
        if ([string](Get-PiProp $Pc 'Architecture' 'x64') -eq 'ARM64') { return @() }
        $model = [string](Get-PiProp $Device 'Model' '')
        $m = ($model.ToLowerInvariant() -replace '[^a-z0-9]', '')
        if (-not $m) { return @() }
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $budget = 15000

        $getText = {
            param([string]$Url)
            $left = $budget - [int]$sw.ElapsedMilliseconds
            if ($left -lt 800) { return $null }
            if (-not (Test-PiAllowedUrl -Url $Url -Vendor $vendor -Policy $Policy)) { return $null }
            $resp = $null
            try {
                $req = [Net.HttpWebRequest]::Create($Url)
                $req.Timeout = [int][Math]::Min($left, 12000)
                $req.ReadWriteTimeout = [int][Math]::Min($left, 12000)
                $req.UserAgent = 'Mozilla/5.0 (PrinterInstaller)'
                $resp = $req.GetResponse()
                if (-not (Test-PiAllowedUrl -Url $resp.ResponseUri.AbsoluteUri -Vendor $vendor -Policy $Policy)) { return $null }
                $sr = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
                $sb = New-Object Text.StringBuilder
                $buf = New-Object char[] 8192
                $total = 0
                while (($n = $sr.Read($buf, 0, $buf.Length)) -gt 0) {
                    [void]$sb.Append($buf, 0, $n); $total += $n
                    if ($total -gt 3000000 -or $sw.ElapsedMilliseconds -gt $budget) { break }
                }
                return $sb.ToString()
            } catch { return $null } finally { if ($resp) { $resp.Close() } }
        }

        $page = & $getText ('https://epson.com/support/' + $m)
        if (-not $page) { return @() }

        $signers = @(ConvertTo-PiArray (Get-PiProp (Get-PiProp $Policy 'Signers') $vendor))
        $signer = ''
        if ($signers.Count -gt 0) { $signer = [string]$signers[0] }
        $support = 'https://epson.com/support/' + $m
        $out = @()
        $seen = @{}
        foreach ($d in [regex]::Matches($page, '"name":"([^"]+)","downloadUrl":"(https://ftp\.epson\.com/[^"]+)"')) {
            $name = [Net.WebUtility]::HtmlDecode($d.Groups[1].Value)
            $url = $d.Groups[2].Value
            if ($seen.ContainsKey($url)) { continue }
            $seen[$url] = $true
            if (-not (Test-PiAllowedUrl -Url $url -Vendor $vendor -Policy $Policy)) { continue }
            $file = [IO.Path]::GetFileName(([Uri]$url).AbsolutePath)
            $ext = [IO.Path]::GetExtension($file).ToLowerInvariant()
            $itype = 'Exe'
            if ($ext -eq '.zip') { $itype = 'Zip' } elseif ($ext -ne '.exe') { continue }
            $kind = 'Suite'; $track = 'Both'; $method = 'VendorSuite'
            if ($name -notmatch 'Combo') {
                if ($name -match 'Scan') { $kind = 'ScanDriver'; $track = 'Scan'; $method = 'VendorScanDriver' }
                elseif ($name -match 'Driver') { $kind = 'DriverOnly'; $track = 'Print'; $method = 'VendorDriverOnly' }
                else { continue }
            }
            $port = 'TcpIp'
            if ($track -eq 'Scan') { $port = 'None' }
            $pk = [pscustomobject]@{
                Url = $url; SupportUrl = $support; FileName = $file; Kind = $kind; Signers = @($signer)
                Silent = $false; SilentArgs = ''; InstallerType = $itype; InfHint = ''; DriverName = ''; Architectures = @('x64')
            }
            $out += [pscustomobject]@{
                Id = ('epson-live-' + ($file.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')); Track = $track; Method = $method
                Vendor = $vendor; Source = 'Live'; Port = $port; Available = $true
                Notes = ('Epson support page "{0}" for {1} (live lookup). No silent switches published; the vendor window opens.' -f $name, $model)
                Package = $pk
            }
        }
        return @($out)
    } catch {
        return @()
    }
}
