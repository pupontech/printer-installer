# providers\brother.ps1 - live lookup on Brother's support site (Source = 'Live').
# Contract: ..\CONTRACTS.md "Providers". PowerShell 5.1, pure ASCII, no BOM.
#
# Endpoint chain (all https://support.brother.com, US site), checked 2026-11-30 against MFC-L2750DW:
#   1. /g/b/downloadtop.aspx?c=us&lang=en&prod=<key>      <key> = model lower case without punctuation
#      plus a region suffix (_us_eu_as, _us, _all ...); an unknown key answers HTTP 410.
#   2. /g/b/downloadlist.aspx?c=us&lang=en&prod=<key>&os=<id>   lists every download as
#      <a href="/g/b/downloadend.aspx?...dlid=dlfNNNNNN_000...">Title</a>
#   3. the same query on /g/b/downloadhowto.aspx contains <a id="downloadfile" href="https://download.brother.com/...">
#      = the direct package URL (e.g. https://download.brother.com/welcome/dlf107285/UNIV-PCL-01101.EXE).
# Whatever the site shows is only trusted when the final URL passes Test-PiAllowedUrl for 'brother'.
# No Brother ARM64 drivers were found, so an ARM64 PC returns nothing. Silent switches are not published on
# these pages, so every option is Silent = false (the vendor window opens). Never throws; 15 s budget.

function Get-PiVendorLiveOptions {
    param([Parameter(Mandatory = $true)]$Device, [Parameter(Mandatory = $true)]$Pc, [Parameter(Mandatory = $true)]$Policy)
    try {
        $vendor = 'brother'
        if ([string](Get-PiProp $Device 'Vendor' '') -ne $vendor) { return @() }
        if ([string](Get-PiProp $Pc 'Architecture' 'x64') -eq 'ARM64') { return @() }
        $model = [string](Get-PiProp $Device 'Model' '')
        $m = ($model.ToLowerInvariant() -replace '\(.*?\)', '' -replace '[^a-z0-9]', '')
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
                $req.Timeout = [int][Math]::Min($left, 8000)
                $req.ReadWriteTimeout = [int][Math]::Min($left, 8000)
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

        $base = 'https://support.brother.com/g/b/'
        $win11 = ([int](Get-PiProp $Pc 'OsBuild' 0) -ge 22000)
        $suffixes = @('_us_eu_as', '_us', '_all', '_eu_as', '_us_as', '_as', '_eu')
        $key = ''
        $top = $null
        foreach ($s in $suffixes) {
            $t = & $getText ($base + 'downloadtop.aspx?c=us&lang=en&prod=' + $m + $s)
            if ($t -and $t -match 'downloadlist\.aspx') { $key = $m + $s; $top = $t; break }
            if ($sw.ElapsedMilliseconds -gt 6000) { break }
        }
        if (-not $key) { return @() }

        # os id: read the label from the page, fall back to the ids seen on 2026-11-30 (10068 = Windows 11, 10013 = Windows 10 64-bit)
        $label = 'Windows 10 \(64-bit\)'; $osId = '10013'
        if ($win11) { $label = 'Windows 11'; $osId = '10068' }
        $om = [regex]::Match($top, '<label for="(\d+)">\s*' + $label + '\s*</label>')
        if ($om.Success) { $osId = $om.Groups[1].Value }

        $list = & $getText ($base + 'downloadlist.aspx?c=us&lang=en&prod=' + $key + '&os=' + $osId)
        if (-not $list) { return @() }
        $rows = @()
        foreach ($a in [regex]::Matches($list, '<a href="(/g/b/downloadend\.aspx[^"]+)">([^<]+)</a>')) {
            $href = $a.Groups[1].Value.Replace('&amp;', '&')
            $title = [Net.WebUtility]::HtmlDecode($a.Groups[2].Value).Trim()
            $rows += [pscustomobject]@{ Href = $href; Title = $title }
        }

        # what we want, in this order: title regex -> kind / track / method
        $wanted = @(
            @{ Rx = '^Printer Driver$';                              Kind = 'DriverOnly'; Track = 'Print'; Method = 'VendorDriverOnly'; Port = 'TcpIp' },
            @{ Rx = '^Scanner Driver$';                              Kind = 'ScanDriver'; Track = 'Scan';  Method = 'VendorScanDriver'; Port = 'None' },
            @{ Rx = '^Universal Printer Driver for PCL';             Kind = 'Universal';  Track = 'Print'; Method = 'VendorUniversal';  Port = 'TcpIp' },
            @{ Rx = '^Full Driver & Software Package$';              Kind = 'Suite';      Track = 'Both';  Method = 'VendorSuite';      Port = 'TcpIp' }
        )
        $signers = @(ConvertTo-PiArray (Get-PiProp (Get-PiProp $Policy 'Signers') $vendor))
        $signer = ''
        if ($signers.Count -gt 0) { $signer = [string]$signers[0] }
        $out = @()
        foreach ($w in $wanted) {
            if ($sw.ElapsedMilliseconds -gt ($budget - 1200)) { break }
            $row = $rows | Where-Object { $_.Title -match $w.Rx } | Select-Object -First 1
            if (-not $row) { continue }
            $page = & $getText ('https://support.brother.com' + $row.Href.Replace('downloadend.aspx', 'downloadhowto.aspx'))
            if (-not $page) { continue }
            $fm = [regex]::Match($page, 'id="downloadfile"\s+href="(https://[^"]+)"')
            if (-not $fm.Success) { continue }
            $url = $fm.Groups[1].Value
            if (-not (Test-PiAllowedUrl -Url $url -Vendor $vendor -Policy $Policy)) { continue }
            $file = [IO.Path]::GetFileName(([Uri]$url).AbsolutePath)
            $ext = [IO.Path]::GetExtension($file).ToLowerInvariant()
            $itype = 'Exe'
            if ($ext -eq '.zip') { $itype = 'Zip' } elseif ($ext -eq '.msi') { $itype = 'Msi' } elseif ($ext -ne '.exe') { continue }
            $dl = [regex]::Match($row.Href, 'dlid=(dlf\d+)')
            $id = 'brother-live-' + $dl.Groups[1].Value
            $pk = [pscustomobject]@{
                Url = $url; SupportUrl = ($base + 'downloadtop.aspx?c=us&lang=en&prod=' + $key); FileName = $file
                Kind = $w.Kind; Signers = @($signer); Silent = $false; SilentArgs = ''; InstallerType = $itype
                InfHint = ''; DriverName = ''; Architectures = @('x64')
            }
            $out += [pscustomobject]@{
                Id = $id; Track = $w.Track; Method = $w.Method; Vendor = $vendor; Source = 'Live'
                Port = $w.Port; Available = $true
                Notes = ('Brother support site download "{0}" for {1} (live lookup). Silent switches not published; the vendor window opens.' -f $row.Title, $model)
                Package = $pk
            }
        }
        return @($out)
    } catch {
        return @()
    }
}
