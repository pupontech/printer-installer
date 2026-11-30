# providers\kyocera.ps1 - live lookup on Kyocera's US download center (Source = 'Live').
# Contract: ..\CONTRACTS.md "Providers". PowerShell 5.1, pure ASCII, no BOM.
#
# Endpoint, checked 2026-11-30 against ECOSYS M6235cidn:
#   https://www.kyoceradocumentsolutions.us/en/support/downloads.name-<base64 of "/us/en/<mfp|printer>/<MODEL>">.html
#   where <MODEL> is the model upper case with no spaces (ECOSYSM6235CIDN). The page embeds a JSON list
#   of downloads: ..."category":"driver","dcLink":"/content/dam/...zip","dcUploadDate":"...","fileName":"KX Driver 8.7.0917.zip"...
#   dcLink is relative to https://www.kyoceradocumentsolutions.us and was confirmed to answer HTTP 200 with
#   the right content type (HEAD only). Silent switches are not published for the KX zip (Setup.exe is GUI),
#   so every option is Silent = false. Never throws; 15 s budget; ARM64 PCs return nothing (no ARM64 KX found).

function Get-PiVendorLiveOptions {
    param([Parameter(Mandatory = $true)]$Device, [Parameter(Mandatory = $true)]$Pc, [Parameter(Mandatory = $true)]$Policy)
    try {
        $vendor = 'kyocera'
        if ([string](Get-PiProp $Device 'Vendor' '') -ne $vendor) { return @() }
        if ([string](Get-PiProp $Pc 'Architecture' 'x64') -eq 'ARM64') { return @() }
        $model = [string](Get-PiProp $Device 'Model' '')
        $m = ($model.ToUpperInvariant() -replace '[^A-Z0-9]', '')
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
                $req.Timeout = [int][Math]::Min($left, 9000)
                $req.ReadWriteTimeout = [int][Math]::Min($left, 9000)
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

        $isMfp = $true
        $scan = Get-PiProp $Device 'Scan' $null
        if ($null -ne $scan) { $isMfp = [bool](Get-PiProp $scan 'IsMultifunction' $true) }
        $kinds = @('mfp', 'printer')
        if (-not $isMfp) { $kinds = @('printer', 'mfp') }

        $page = $null
        foreach ($k in $kinds) {
            $path = '/us/en/' + $k + '/' + $m
            $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($path))
            $t = & $getText ('https://www.kyoceradocumentsolutions.us/en/support/downloads.name-' + $b64 + '.html')
            if ($t -and $t -match '"dcLink"') { $page = $t; break }
        }
        if (-not $page) { return @() }

        $signers = @(ConvertTo-PiArray (Get-PiProp (Get-PiProp $Policy 'Signers') $vendor))
        $signer = ''
        if ($signers.Count -gt 0) { $signer = [string]$signers[0] }
        $support = 'https://www.kyoceradocumentsolutions.com/support_product/index_en.html'
        $out = @()
        $seenIds = @{}
        foreach ($d in [regex]::Matches($page, '"category":"driver","dcLink":"([^"]+)","dcUploadDate":"([^"]*)","fileName":"([^"]+)"')) {
            $link = $d.Groups[1].Value.Replace('&', '&')
            $file = $d.Groups[3].Value
            $kind = ''; $track = ''; $method = ''; $port = ''; $itype = ''
            if ($file -match '^KX Driver.*\.zip$') { $kind = 'DriverOnly'; $track = 'Print'; $method = 'VendorDriverOnly'; $port = 'TcpIp'; $itype = 'Zip' }
            elseif ($file -match 'TWAIN.*\.exe$') { $kind = 'ScanDriver'; $track = 'Scan'; $method = 'VendorScanDriver'; $port = 'None'; $itype = 'Exe' }
            else { continue }
            if ($link.StartsWith('/')) { $link = 'https://www.kyoceradocumentsolutions.us' + $link }
            if (-not (Test-PiAllowedUrl -Url $link -Vendor $vendor -Policy $Policy)) { continue }
            $id = 'kyocera-live-' + (($file.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-'))
            if ($seenIds.ContainsKey($id)) { continue }
            $seenIds[$id] = $true
            $pk = [pscustomobject]@{
                Url = $link; SupportUrl = $support; FileName = $file; Kind = $kind; Signers = @($signer)
                Silent = $false; SilentArgs = ''; InstallerType = $itype; InfHint = ''; DriverName = ''; Architectures = @('x64')
            }
            $out += [pscustomobject]@{
                Id = $id; Track = $track; Method = $method; Vendor = $vendor; Source = 'Live'; Port = $port; Available = $true
                Notes = ('Kyocera download center "{0}" listed for {1} (live lookup, uploaded {2}). No silent switches published.' -f $file, $model, $d.Groups[2].Value)
                Package = $pk
            }
        }
        return @($out)
    } catch {
        return @()
    }
}
