# providers\hp.ps1 - live lookup on HP's support site (Source = 'Live').
# Contract: ..\CONTRACTS.md "Providers". PowerShell 5.1, pure ASCII, no BOM.
#
# STATUS (checked 2026-11-30): this provider can confirm the model exists on HP's support site but cannot
# return a package URL today, so it normally returns @() and the engine adds the hand-off option itself.
#   What works:  GET https://support.hp.com/wcc-services/searchresult/us-en?q=<model>&context=pdp&navigation=true
#                &authState=anonymous&template=PRODUCT  -> JSON with the product page, e.g.
#                "targetUrl":"/product/troubleshooting/hp-laserjet-pro-mfp-m428-m429-f-series/model/19204098"
#   What does not: HP's driver list (support.hp.com/us-en/drivers/selfservice/...) is a script-rendered page and
#                the JSON service behind it (/wcc-services/swd-v2/driverDetails, POST) answered with an empty
#                body for the payload that could be guessed; its real payload was not documented anywhere reachable,
#                and HP's ftp.hp.com has no directory listing. Nothing here is guessed or invented.
# So: when a driver entry can be read from the answer it is returned, otherwise nothing. Only support.hp.com
# (inside AllowedDomains 'hp.com') is contacted. ARM64 PCs return nothing. Never throws; 15 s budget.

function Get-PiVendorLiveOptions {
    param([Parameter(Mandatory = $true)]$Device, [Parameter(Mandatory = $true)]$Pc, [Parameter(Mandatory = $true)]$Policy)
    try {
        $vendor = 'hp'
        if ([string](Get-PiProp $Device 'Vendor' '') -ne $vendor) { return @() }
        if ([string](Get-PiProp $Pc 'Architecture' 'x64') -eq 'ARM64') { return @() }
        $model = ([string](Get-PiProp $Device 'Model' '')).Trim()
        if (-not $model) { return @() }
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $budget = 15000

        $url = 'https://support.hp.com/wcc-services/searchresult/us-en?q=' + [Uri]::EscapeDataString($model) + '&context=pdp&navigation=true&authState=anonymous&template=PRODUCT'
        if (-not (Test-PiAllowedUrl -Url $url -Vendor $vendor -Policy $Policy)) { return @() }
        $text = $null
        $resp = $null
        try {
            $req = [Net.HttpWebRequest]::Create($url)
            $req.Timeout = $budget
            $req.ReadWriteTimeout = $budget
            $req.Accept = 'application/json'
            $req.UserAgent = 'Mozilla/5.0 (PrinterInstaller)'
            $resp = $req.GetResponse()
            $sr = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
            $text = $sr.ReadToEnd()
        } catch { $text = $null } finally { if ($resp) { $resp.Close() } }
        if (-not $text) { return @() }

        # Only a direct download URL on an allowed HP host counts. The search answer normally has none.
        $out = @()
        $signers = @(ConvertTo-PiArray (Get-PiProp (Get-PiProp $Policy 'Signers') $vendor))
        $signer = ''
        if ($signers.Count -gt 0) { $signer = [string]$signers[0] }
        $seen = @{}
        foreach ($m in [regex]::Matches($text, 'https://ftp(?:\.ext)?\.hp\.com/[^"\\\s]+\.(?:exe|zip)')) {
            $u = $m.Value
            if ($seen.ContainsKey($u)) { continue }
            $seen[$u] = $true
            if (-not (Test-PiAllowedUrl -Url $u -Vendor $vendor -Policy $Policy)) { continue }
            $file = [IO.Path]::GetFileName(([Uri]$u).AbsolutePath)
            $itype = 'Exe'
            if ($file.ToLowerInvariant().EndsWith('.zip')) { $itype = 'Zip' }
            $out += [pscustomobject]@{
                Id = ('hp-live-' + ($file.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')); Track = 'Print'; Method = 'VendorDriverOnly'
                Vendor = $vendor; Source = 'Live'; Port = 'TcpIp'; Available = $true
                Notes = ('Download URL found in HP support search for {0} (live lookup). Silent switches not published.' -f $model)
                Package = [pscustomobject]@{
                    Url = $u; SupportUrl = 'https://support.hp.com/us-en/drivers'; FileName = $file; Kind = 'DriverOnly'; Signers = @($signer)
                    Silent = $false; SilentArgs = ''; InstallerType = $itype; InfHint = ''; DriverName = ''; Architectures = @('x64')
                }
            }
        }
        return @($out)
    } catch {
        return @()
    }
}
