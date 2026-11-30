# providers\canon.ps1 - live lookup on Canon's Asia support site (Source = 'Live').
# Contract: ..\CONTRACTS.md "Providers". PowerShell 5.1, pure ASCII, no BOM.
#
# Endpoint chain, checked 2026-11-30 against imageCLASS MF445dw:
#   1. https://asia.canon/en/support/<Series Model>/model   lists the model's downloads as
#      <a href="/en/support/0101310501?model=...">[Windows 64bit] Generic Plus UFR II Printer Driver V3.50</a>
#      (needs the series word: "imageCLASS MF445dw"; MF/LBP models are tried as imageCLASS then i-SENSYS).
#   2. each download page links to https://pdisp01.c-wss.com/gdl/WWUFORedirectTarget.do?id=...
#      which answers HTTP 302 with Location: https://gdlp01.c-wss.com/gds/5/0100013105/01/GPlus_UFRII_Driver_V350_W64_00.exe
#      (the redirect is read, never followed, and the final URL must pass Test-PiAllowedUrl).
# imageRUNNER / ADVANCE copiers are not on the Asia model pages under these names, so they usually return nothing.
# Canon publishes no silent switches on these pages: Silent = false. ARM64 PCs return nothing.
# Never throws; 15 s budget.

function Get-PiVendorLiveOptions {
    param([Parameter(Mandatory = $true)]$Device, [Parameter(Mandatory = $true)]$Pc, [Parameter(Mandatory = $true)]$Policy)
    try {
        $vendor = 'canon'
        if ([string](Get-PiProp $Device 'Vendor' '') -ne $vendor) { return @() }
        if ([string](Get-PiProp $Pc 'Architecture' 'x64') -eq 'ARM64') { return @() }
        $model = ([string](Get-PiProp $Device 'Model' '')).Trim()
        if (-not $model) { return @() }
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
        $getLocation = {
            param([string]$Url)
            $left = $budget - [int]$sw.ElapsedMilliseconds
            if ($left -lt 800) { return '' }
            if (-not (Test-PiAllowedUrl -Url $Url -Vendor $vendor -Policy $Policy)) { return '' }
            $resp = $null
            try {
                $req = [Net.HttpWebRequest]::Create($Url)
                $req.AllowAutoRedirect = $false
                $req.Method = 'HEAD'
                $req.Timeout = [int][Math]::Min($left, 6000)
                $req.UserAgent = 'Mozilla/5.0 (PrinterInstaller)'
                $resp = $req.GetResponse()
                $loc = [string]$resp.Headers['Location']
                if ($loc -and (Test-PiAllowedUrl -Url $loc -Vendor $vendor -Policy $Policy)) { return $loc }
                return ''
            } catch { return '' } finally { if ($resp) { $resp.Close() } }
        }

        # model page: the series word is part of the page name
        $names = @($model)
        if ($model -match '^(MF|LBP)\d') { $names = @(('imageCLASS ' + $model), ('i-SENSYS ' + $model)) }
        $list = $null
        foreach ($n in $names) {
            $t = & $getText ('https://asia.canon/en/support/' + [Uri]::EscapeDataString($n) + '/model')
            if ($t -and $t -match '/en/support/0\d{9}') { $list = $t; break }
        }
        if (-not $list) { return @() }

        $rows = @()
        foreach ($a in [regex]::Matches($list, '<a href="(/en/support/0\d{9})[^"]*">\s*([^<]+?)\s*</a>')) {
            $rows += [pscustomobject]@{ Href = $a.Groups[1].Value; Title = [Net.WebUtility]::HtmlDecode($a.Groups[2].Value).Trim() }
        }
        $cmds = @(ConvertTo-PiArray (Get-PiProp $Device 'CommandSets' @()))
        $hasPcl = (@($cmds | Where-Object { $_ -match 'PCL' }).Count -gt 0)
        $wanted = @(
            @{ Rx = '^\[Windows 64bit\] Generic Plus UFR II Printer Driver'; Kind = 'Universal';  Track = 'Print'; Method = 'VendorUniversal';  Port = 'TcpIp'; Cmd = 'UFR'; Driver = 'Canon Generic Plus UFR II' },
            @{ Rx = '^\[Windows 64bit\] (?!Generic).*(UFRII|UFR II|PCL).*Printer Driver'; Kind = 'DriverOnly'; Track = 'Print'; Method = 'VendorDriverOnly'; Port = 'TcpIp'; Cmd = ''; Driver = '' },
            @{ Rx = '^\[Windows 64bit\] .*ScanGear';                        Kind = 'ScanDriver'; Track = 'Scan';  Method = 'VendorScanDriver'; Port = 'None'; Cmd = ''; Driver = '' }
        )
        if ($hasPcl) {
            $wanted += @{ Rx = '^\[Windows 64bit\] Generic Plus PCL6 Printer Driver'; Kind = 'Universal'; Track = 'Print'; Method = 'VendorUniversal'; Port = 'TcpIp'; Cmd = 'PCL'; Driver = 'Canon Generic Plus PCL6' }
        }
        $signers = @(ConvertTo-PiArray (Get-PiProp (Get-PiProp $Policy 'Signers') $vendor))
        $signer = ''
        if ($signers.Count -gt 0) { $signer = [string]$signers[0] }

        $out = @()
        foreach ($w in $wanted) {
            if ($sw.ElapsedMilliseconds -gt ($budget - 2500)) { break }
            $row = $rows | Where-Object { $_.Title -match $w.Rx } | Select-Object -First 1
            if (-not $row) { continue }
            $page = & $getText ('https://asia.canon' + $row.Href)
            if (-not $page) { continue }
            $rm = [regex]::Match($page, 'https://pdisp01\.c-wss\.com/gdl/WWUFORedirectTarget\.do\?[^"''<> ]+')
            if (-not $rm.Success) { continue }
            $loc = & $getLocation ($rm.Value.Replace('&amp;', '&'))
            if (-not $loc) { continue }
            $file = [IO.Path]::GetFileName(([Uri]$loc).AbsolutePath)
            $ext = [IO.Path]::GetExtension($file).ToLowerInvariant()
            $itype = 'Exe'
            if ($ext -eq '.zip') { $itype = 'Zip' } elseif ($ext -ne '.exe') { continue }
            $pk = [pscustomobject]@{
                Url = $loc; SupportUrl = ('https://asia.canon' + $row.Href); FileName = $file; Kind = $w.Kind; Signers = @($signer)
                Silent = $false; SilentArgs = ''; InstallerType = $itype; InfHint = ''; DriverName = $w.Driver; Architectures = @('x64')
            }
            $opt = [pscustomobject]@{
                Id = ('canon-live-' + ($file.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')); Track = $w.Track; Method = $w.Method
                Vendor = $vendor; Source = 'Live'; Port = $w.Port; Available = $true
                Notes = ('Canon support page "{0}" for {1} (live lookup). No silent switches published; the vendor window opens.' -f $row.Title, $model)
                Package = $pk
            }
            if ($w.Cmd) { $opt | Add-Member -NotePropertyName RequiresCommandSet -NotePropertyValue $w.Cmd }
            $out += $opt
        }
        return @($out)
    } catch {
        return @()
    }
}
