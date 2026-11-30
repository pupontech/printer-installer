# Discovery.psm1 - network and PC discovery helpers for stages 1 (Find) and 2 (Identify).
# Contract: ..\CONTRACTS.md. PowerShell 5.1, pure ASCII, no BOM. Read-only: nothing here changes the PC.
# Every network call has a short timeout and never throws out of the helper (returns $null / nothing).
# SNMP is hand-built v1 (PowerShell 5.1 has no SNMP module); IPP is a binary request over HTTP.
Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -DisableNameChecking

# ---------------------------------------------------------------------------------------------
# Small byte helpers. Byte arrays are returned with "return ,$x" and always re-cast with [byte[]].
# ---------------------------------------------------------------------------------------------
function Join-PiBytes {
    param([object[]]$Parts)
    $l = New-Object 'System.Collections.Generic.List[byte]'
    foreach ($p in $Parts) { if ($null -ne $p) { $l.AddRange([byte[]]$p) } }
    return ,$l.ToArray()
}

function Get-PiU16 { param([byte[]]$D, [int]$P) return [int](($D[$P] -shl 8) -bor $D[$P + 1]) }

# ---------------------------------------------------------------------------------------------
# BER / SNMP v1
# ---------------------------------------------------------------------------------------------
function New-PiBer {
    param([int]$Tag, [byte[]]$Content)
    $l = New-Object 'System.Collections.Generic.List[byte]'
    $l.Add([byte]$Tag)
    $n = $Content.Length
    if ($n -lt 128) { $l.Add([byte]$n) }
    elseif ($n -lt 256) { $l.Add([byte]0x81); $l.Add([byte]$n) }
    else { $l.Add([byte]0x82); $l.Add([byte]($n -shr 8)); $l.Add([byte]($n -band 255)) }
    $l.AddRange($Content)
    return ,$l.ToArray()
}

function New-PiBerInt {
    param([long]$Value)
    $b = New-Object 'System.Collections.Generic.List[byte]'
    $v = $Value
    do { $b.Insert(0, [byte]($v -band 0xFF)); $v = $v -shr 8 } while ($v -gt 0)
    if ($b[0] -band 0x80) { $b.Insert(0, [byte]0) }
    return ,(New-PiBer 0x02 $b.ToArray())
}

function ConvertTo-PiBerOid {
    param([string]$Oid)
    $p = @($Oid.Split('.') | ForEach-Object { [int]$_ })
    $out = New-Object 'System.Collections.Generic.List[byte]'
    $out.Add([byte](40 * $p[0] + $p[1]))
    for ($i = 2; $i -lt $p.Count; $i++) {
        $v = $p[$i]
        $tmp = New-Object 'System.Collections.Generic.List[byte]'
        $tmp.Add([byte]($v -band 0x7F))
        $v = $v -shr 7
        while ($v -gt 0) { $tmp.Insert(0, [byte](($v -band 0x7F) -bor 0x80)); $v = $v -shr 7 }
        $out.AddRange($tmp)
    }
    return ,$out.ToArray()
}

function New-PiSnmpGet {
    param([string]$Oid, [string]$Community = 'public', [int]$RequestId = 1)
    $oidTlv = New-PiBer 0x06 (ConvertTo-PiBerOid $Oid)
    $nullTlv = New-PiBer 0x05 ([byte[]]@())
    $varbind = New-PiBer 0x30 (Join-PiBytes @($oidTlv, $nullTlv))
    $vbl = New-PiBer 0x30 $varbind
    $pdu = New-PiBer 0xA0 (Join-PiBytes @((New-PiBerInt $RequestId), (New-PiBerInt 0), (New-PiBerInt 0), $vbl))
    $comm = New-PiBer 0x04 ([Text.Encoding]::ASCII.GetBytes($Community))
    $msg = New-PiBer 0x30 (Join-PiBytes @((New-PiBerInt 0), $comm, $pdu))
    return ,$msg
}

function Read-PiBerTlv {
    param([byte[]]$Data, [int]$Pos)
    if ($Pos + 2 -gt $Data.Length) { return $null }
    $tag = [int]$Data[$Pos]
    $len = [int]$Data[$Pos + 1]
    $p = $Pos + 2
    if ($len -band 0x80) {
        $nb = $len -band 0x7F
        if ($nb -lt 1 -or $nb -gt 3 -or ($p + $nb) -gt $Data.Length) { return $null }
        $len = 0
        for ($i = 0; $i -lt $nb; $i++) { $len = ($len -shl 8) -bor [int]$Data[$p + $i] }
        $p += $nb
    }
    if (($p + $len) -gt $Data.Length) { return $null }
    return @{ Tag = $tag; Start = $p; Len = $len; Next = ($p + $len) }
}

function Get-PiBerChildren {
    # Emits the child TLVs one by one; call as @(Get-PiBerChildren ...).
    param([byte[]]$Data, [int]$Start, [int]$Len)
    $pos = $Start
    $end = $Start + $Len
    while ($pos -lt $end) {
        $t = Read-PiBerTlv $Data $pos
        if ($null -eq $t) { break }
        $t
        $pos = $t.Next
    }
}

function ConvertFrom-PiBerValue {
    param([byte[]]$Data, $Tlv)
    switch ($Tlv.Tag) {
        0x04 { return ([Text.Encoding]::UTF8.GetString($Data, $Tlv.Start, $Tlv.Len)).TrimEnd([char]0) }
        0x06 {
            if ($Tlv.Len -lt 1) { return '' }
            $first = [int]$Data[$Tlv.Start]
            $a = [Math]::Min(2, [int][Math]::Floor($first / 40))
            $parts = New-Object 'System.Collections.Generic.List[string]'
            $parts.Add([string]$a); $parts.Add([string]($first - 40 * $a))
            $v = 0L
            for ($i = 1; $i -lt $Tlv.Len; $i++) {
                $b = [int]$Data[$Tlv.Start + $i]
                $v = ($v * 128) + ($b -band 0x7F)
                if (-not ($b -band 0x80)) { $parts.Add([string]$v); $v = 0L }
            }
            return ($parts -join '.')
        }
        { $_ -in 0x02, 0x41, 0x42, 0x43, 0x46 } {
            $v = 0L
            for ($i = 0; $i -lt $Tlv.Len; $i++) { $v = ($v * 256) + [int]$Data[$Tlv.Start + $i] }
            return $v
        }
        default { return $null }   # NULL, noSuchObject (0x80), noSuchInstance (0x81), endOfMibView (0x82)
    }
}

function ConvertFrom-PiSnmpResponse {
    # Returns the value of the first varbind, or $null on any error / missing object.
    param([byte[]]$Data)
    try {
        $t = Read-PiBerTlv $Data 0
        if ($null -eq $t -or $t.Tag -ne 0x30) { return $null }
        $c = @(Get-PiBerChildren $Data $t.Start $t.Len)
        if ($c.Count -lt 3) { return $null }
        $pdu = $c[2]
        if ($pdu.Tag -ne 0xA2) { return $null }
        $pc = @(Get-PiBerChildren $Data $pdu.Start $pdu.Len)
        if ($pc.Count -lt 4) { return $null }
        $es = ConvertFrom-PiBerValue $Data $pc[1]
        if ($es -ne 0) { return $null }
        $vbs = @(Get-PiBerChildren $Data $pc[3].Start $pc[3].Len)
        if ($vbs.Count -lt 1) { return $null }
        $vc = @(Get-PiBerChildren $Data $vbs[0].Start $vbs[0].Len)
        if ($vc.Count -lt 2) { return $null }
        return (ConvertFrom-PiBerValue $Data $vc[1])
    } catch { return $null }
}

function Disable-PiUdpConnReset {
    # Windows raises WSAECONNRESET on a UDP socket when an ICMP port-unreachable comes back; switch that off.
    param($Udp)
    try { [void]$Udp.Client.IOControl(-1744830452, [byte[]]@(0, 0, 0, 0), $null) } catch { }
}

function Get-PiSnmpValue {
    # One SNMP v1 GET. Returns the value (string / number) or $null.
    param([Parameter(Mandatory = $true)][string]$Address, [Parameter(Mandatory = $true)][string]$Oid,
          [string]$Community = 'public', [int]$TimeoutMs = 1500)
    $udp = $null
    try {
        $udp = New-Object Net.Sockets.UdpClient
        $udp.Client.ReceiveTimeout = $TimeoutMs
        $udp.Connect($Address, 161)
        $req = [byte[]](New-PiSnmpGet -Oid $Oid -Community $Community)
        [void]$udp.Send($req, $req.Length)
        $ep = [Net.IPEndPoint]::new([Net.IPAddress]::Any, 0)
        $resp = $udp.Receive([ref]$ep)
        return (ConvertFrom-PiSnmpResponse -Data $resp)
    } catch { return $null }
    finally { if ($udp) { $udp.Close() } }
}

# ---------------------------------------------------------------------------------------------
# Local network helpers
# ---------------------------------------------------------------------------------------------
function Get-PiLocalIPv4 {
    # Emits @{ Address; PrefixLength } for each usable local IPv4 address.
    try {
        foreach ($ni in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne 'Up') { continue }
            if ($ni.NetworkInterfaceType -eq 'Loopback' -or $ni.NetworkInterfaceType -eq 'Tunnel') { continue }
            if ($ni.Description -match 'VMware|VirtualBox|Npcap|Loopback') { continue }
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
                if ($ua.Address.AddressFamily -ne 'InterNetwork') { continue }
                $s = $ua.Address.ToString()
                if ($s -like '169.254.*' -or $s -like '127.*') { continue }
                @{ Address = $s; PrefixLength = [int]$ua.PrefixLength }
            }
        }
    } catch { }
}

function Test-PiPortsOpen {
    # Connects to all ports at once. Returns a hashtable keyed by the port as a string.
    param([Parameter(Mandatory = $true)][string]$Address, [Parameter(Mandatory = $true)][int[]]$Ports, [int]$TimeoutMs = 1200)
    $res = @{}
    $clients = @{}
    $iars = @{}
    foreach ($p in $Ports) {
        $c = New-Object Net.Sockets.TcpClient
        $clients[$p] = $c
        try { $iars[$p] = $c.BeginConnect($Address, $p, $null, $null) } catch { $iars[$p] = $null }
    }
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    foreach ($p in $Ports) {
        $ok = $false
        if ($null -ne $iars[$p]) {
            $left = [int][Math]::Max(1, ($deadline - (Get-Date)).TotalMilliseconds)
            try { $ok = [bool]($iars[$p].AsyncWaitHandle.WaitOne($left, $false) -and $clients[$p].Connected) } catch { $ok = $false }
        }
        $res[[string]$p] = $ok
        try { $clients[$p].Close() } catch { }
    }
    return $res
}

function New-PiMulticastSockets {
    # One UDP socket per local IPv4 interface (or one default socket), multicast interface set.
    $made = 0
    foreach ($a in @(Get-PiLocalIPv4)) {
        try {
            $ip = [Net.IPAddress]::Parse($a.Address)
            $u = New-Object Net.Sockets.UdpClient
            $u.Client.Bind([Net.IPEndPoint]::new($ip, 0))
            Disable-PiUdpConnReset $u
            try { $u.Client.SetSocketOption([Net.Sockets.SocketOptionLevel]::IP, [Net.Sockets.SocketOptionName]::MulticastInterface, $ip.GetAddressBytes()) } catch { }
            try { $u.Client.SetSocketOption([Net.Sockets.SocketOptionLevel]::IP, [Net.Sockets.SocketOptionName]::MulticastTimeToLive, 2) } catch { }
            $made++
            $u
        } catch { }
    }
    if ($made -eq 0) {
        try { $u = New-Object Net.Sockets.UdpClient; Disable-PiUdpConnReset $u; $u } catch { }
    }
}

function Receive-PiUdpAll {
    # Collects packets from all sockets for WaitMs. Emits @{ Source; Data }.
    param($Sockets, [int]$WaitMs)
    $end = (Get-Date).AddMilliseconds($WaitMs)
    while ((Get-Date) -lt $end) {
        $any = $false
        foreach ($s in $Sockets) {
            try {
                while ($s.Available -gt 0) {
                    $ep = [Net.IPEndPoint]::new([Net.IPAddress]::Any, 0)
                    $d = $s.Receive([ref]$ep)
                    $any = $true
                    @{ Source = $ep.Address.ToString(); Data = $d }
                }
            } catch { }
        }
        if (-not $any) { Start-Sleep -Milliseconds 40 }
    }
}

function Close-PiSockets { param($Sockets) foreach ($s in $Sockets) { try { $s.Close() } catch { } } }

# ---------------------------------------------------------------------------------------------
# SNMP subnet sweep
# ---------------------------------------------------------------------------------------------
function Find-PiSnmpPrinters {
    # Sends sysDescr GETs to every host of the local /24s, collects replies for WaitMs, keeps the ones that
    # look like printers (sysDescr wording, or TCP 9100/631 open). Emits @{ Address; SysDescr }.
    param([int]$WaitMs = 3000, [int]$MaxSubnets = 4)
    $udp = $null
    try {
        $bases = @()
        foreach ($a in @(Get-PiLocalIPv4)) {
            $o = $a.Address.Split('.')
            $b = '{0}.{1}.{2}' -f $o[0], $o[1], $o[2]
            if ($bases -notcontains $b) { $bases += $b }
        }
        if ($bases.Count -eq 0) { return }
        if ($bases.Count -gt $MaxSubnets) { $bases = @($bases[0..($MaxSubnets - 1)]) }
        $udp = New-Object Net.Sockets.UdpClient
        Disable-PiUdpConnReset $udp
        $req = [byte[]](New-PiSnmpGet -Oid '1.3.6.1.2.1.1.1.0' -RequestId 7)
        foreach ($b in $bases) {
            for ($i = 1; $i -le 254; $i++) {
                try { [void]$udp.Send($req, $req.Length, ('{0}.{1}' -f $b, $i), 161) } catch { }
            }
        }
        $found = @{}
        foreach ($pkt in @(Receive-PiUdpAll -Sockets @($udp) -WaitMs $WaitMs)) {
            $v = ConvertFrom-PiSnmpResponse -Data $pkt.Data
            if ($null -ne $v -and -not $found.ContainsKey($pkt.Source)) { $found[$pkt.Source] = [string]$v }
        }
        foreach ($addr in @($found.Keys | Sort-Object { [Version]$_ })) {
            $d = $found[$addr]
            $looks = $d -match '(?i)print|laser|jet|MFC|DCP|brother|canon|epson|kyocera|ecosys|taskalfa|xerox|ricoh|lexmark|konica|minolta|sharp|oki|samsung|pixma|officejet|deskjet|envy'
            if (-not $looks) {
                $pp = Test-PiPortsOpen -Address $addr -Ports @(9100, 631) -TimeoutMs 500
                $looks = ($pp['9100'] -or $pp['631'])
            }
            if ($looks) { @{ Address = $addr; SysDescr = $d } }
        }
    } catch { }
    finally { if ($udp) { $udp.Close() } }
}

# ---------------------------------------------------------------------------------------------
# mDNS (DNS-SD)
# ---------------------------------------------------------------------------------------------
function New-PiDnsQuery {
    param([string[]]$Names)
    $l = New-Object 'System.Collections.Generic.List[byte]'
    $l.AddRange([byte[]]@(0, 0, 0, 0, 0, [byte]$Names.Count, 0, 0, 0, 0, 0, 0))
    foreach ($n in $Names) {
        foreach ($label in $n.Split('.')) {
            $b = [Text.Encoding]::UTF8.GetBytes($label)
            $l.Add([byte]$b.Length); $l.AddRange($b)
        }
        $l.Add([byte]0)
        $l.AddRange([byte[]]@(0, 12, 0, 1))   # PTR, class IN
    }
    return ,$l.ToArray()
}

function Read-PiDnsName {
    param([byte[]]$D, [int]$Pos)
    $labels = @()
    $p = $Pos
    $next = -1
    $hops = 0
    while ($true) {
        if ($p -ge $D.Length) { return $null }
        $len = [int]$D[$p]
        if ($len -eq 0) { $p++; break }
        if (($len -band 0xC0) -eq 0xC0) {
            if (($p + 1) -ge $D.Length) { return $null }
            $ptr = (($len -band 0x3F) -shl 8) -bor [int]$D[$p + 1]
            if ($next -lt 0) { $next = $p + 2 }
            $p = $ptr
            $hops++
            if ($hops -gt 20) { return $null }
            continue
        }
        $p++
        if (($p + $len) -gt $D.Length) { return $null }
        $labels += [Text.Encoding]::UTF8.GetString($D, $p, $len)
        $p += $len
    }
    if ($next -lt 0) { $next = $p }
    return @{ Name = ($labels -join '.'); Next = $next }
}

function ConvertFrom-PiDnsPacket {
    # Emits one hashtable per resource record: Name, Type, Ip, Target, Port, Txt.
    param([byte[]]$D)
    try {
        if ($D.Length -lt 12) { return }
        $qd = Get-PiU16 $D 4
        $total = (Get-PiU16 $D 6) + (Get-PiU16 $D 8) + (Get-PiU16 $D 10)
        $p = 12
        for ($i = 0; $i -lt $qd; $i++) {
            $n = Read-PiDnsName $D $p
            if ($null -eq $n) { return }
            $p = $n.Next + 4
        }
        for ($i = 0; $i -lt $total; $i++) {
            $n = Read-PiDnsName $D $p
            if ($null -eq $n) { return }
            $p = $n.Next
            if (($p + 10) -gt $D.Length) { return }
            $type = Get-PiU16 $D $p
            $rdlen = Get-PiU16 $D ($p + 8)
            $rd = $p + 10
            if (($rd + $rdlen) -gt $D.Length) { return }
            $rec = @{ Name = $n.Name.ToLowerInvariant(); Type = $type; Ip = ''; Target = ''; Port = 0; Txt = @{} }
            if ($type -eq 1 -and $rdlen -eq 4) {
                $rec.Ip = '{0}.{1}.{2}.{3}' -f $D[$rd], $D[$rd + 1], $D[$rd + 2], $D[$rd + 3]
            } elseif ($type -eq 12) {
                $t = Read-PiDnsName $D $rd
                if ($t) { $rec.Target = $t.Name.ToLowerInvariant() }
            } elseif ($type -eq 33 -and $rdlen -ge 7) {
                $rec.Port = Get-PiU16 $D ($rd + 4)
                $t = Read-PiDnsName $D ($rd + 6)
                if ($t) { $rec.Target = $t.Name.ToLowerInvariant() }
            } elseif ($type -eq 16) {
                $q = $rd
                while ($q -lt ($rd + $rdlen)) {
                    $sl = [int]$D[$q]; $q++
                    if (($q + $sl) -gt ($rd + $rdlen)) { break }
                    $s = [Text.Encoding]::UTF8.GetString($D, $q, $sl)
                    $eq = $s.IndexOf('=')
                    if ($eq -gt 0) { $rec.Txt[$s.Substring(0, $eq).ToLowerInvariant()] = $s.Substring($eq + 1) }
                    $q += $sl
                }
            }
            $rec
            $p = $rd + $rdlen
        }
    } catch { }
}

function Find-PiMdnsPrinters {
    # Browses _ipp/_ipps/_pdl-datastream/_uscan/_printer. Emits one object per printer address:
    # Address, Instance, Services, Ty, Product, UsbMfg, UsbMdl, Note.
    param([int]$WaitMs = 3000)
    $socks = @()
    try {
        $socks = @(New-PiMulticastSockets)
        if ($socks.Count -eq 0) { return }
        $services = @('_ipp._tcp.local', '_ipps._tcp.local', '_pdl-datastream._tcp.local', '_uscan._tcp.local', '_printer._tcp.local')
        $q = [byte[]](New-PiDnsQuery -Names $services)
        $dest = [Net.IPEndPoint]::new([Net.IPAddress]::Parse('224.0.0.251'), 5353)
        $pkts = @()
        foreach ($round in 1, 2) {
            foreach ($s in $socks) { try { [void]$s.Send($q, $q.Length, $dest) } catch { } }
            $pkts += @(Receive-PiUdpAll -Sockets $socks -WaitMs ([int]($WaitMs / 2)))
        }
        $ptr = @{}; $srv = @{}; $addr = @{}; $txt = @{}; $src = @{}
        foreach ($pkt in $pkts) {
            foreach ($r in @(ConvertFrom-PiDnsPacket -D $pkt.Data)) {
                switch ($r.Type) {
                    12 { if ($r.Target) { $ptr[$r.Target] = $r.Name; $src[$r.Target] = $pkt.Source } }
                    33 { $srv[$r.Name] = $r.Target }
                    1  { $addr[$r.Name] = $r.Ip }
                    16 { if (-not $txt.ContainsKey($r.Name)) { $txt[$r.Name] = @{} }; foreach ($k in $r.Txt.Keys) { $txt[$r.Name][$k] = $r.Txt[$k] } }
                }
            }
        }
        $byIp = @{}
        foreach ($inst in $ptr.Keys) {
            $ip = ''
            if ($srv.ContainsKey($inst) -and $addr.ContainsKey($srv[$inst])) { $ip = $addr[$srv[$inst]] }
            if (-not $ip -and $src.ContainsKey($inst)) { $ip = $src[$inst] }
            if (-not $ip) { continue }
            if (-not $byIp.ContainsKey($ip)) {
                $byIp[$ip] = [pscustomobject]@{ Address = $ip; Instance = ''; Services = @(); Ty = ''; Product = ''; UsbMfg = ''; UsbMdl = ''; Note = '' }
            }
            $o = $byIp[$ip]
            if (-not $o.Instance) { $o.Instance = ($inst -split '\._', 2)[0] }
            $o.Services = @($o.Services + $ptr[$inst] | Select-Object -Unique)
            if ($txt.ContainsKey($inst)) {
                $t = $txt[$inst]
                foreach ($pair in @(@('ty', 'Ty'), @('product', 'Product'), @('usb_mfg', 'UsbMfg'), @('usb_mdl', 'UsbMdl'), @('note', 'Note'))) {
                    if ($t.ContainsKey($pair[0]) -and -not $o.($pair[1])) { $o.($pair[1]) = [string]$t[$pair[0]] }
                }
            }
        }
        foreach ($k in @($byIp.Keys | Sort-Object { [Version]$_ })) { $byIp[$k] }
    } catch { }
    finally { Close-PiSockets $socks }
}

function Find-PiWsdScanners {
    # WS-Discovery probe for scan devices (wscn:ScanDeviceType). Emits the IPv4 addresses that answered.
    param([int]$WaitMs = 2000)
    $socks = @()
    try {
        $socks = @(New-PiMulticastSockets)
        if ($socks.Count -eq 0) { return }
        $xml = '<?xml version="1.0" encoding="utf-8"?><soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope" ' +
            'xmlns:wsa="http://schemas.xmlsoap.org/ws/2004/08/addressing" xmlns:wsd="http://schemas.xmlsoap.org/ws/2005/04/discovery" ' +
            'xmlns:wscn="http://schemas.microsoft.com/windows/2006/08/wdp/scan"><soap:Header>' +
            '<wsa:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</wsa:To>' +
            '<wsa:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</wsa:Action>' +
            ('<wsa:MessageID>urn:uuid:{0}</wsa:MessageID>' -f [guid]::NewGuid()) +
            '</soap:Header><soap:Body><wsd:Probe><wsd:Types>wscn:ScanDeviceType</wsd:Types></wsd:Probe></soap:Body></soap:Envelope>'
        $bytes = [Text.Encoding]::UTF8.GetBytes($xml)
        $dest = [Net.IPEndPoint]::new([Net.IPAddress]::Parse('239.255.255.250'), 3702)
        foreach ($s in $socks) { try { [void]$s.Send($bytes, $bytes.Length, $dest) } catch { } }
        $seen = @{}
        foreach ($pkt in @(Receive-PiUdpAll -Sockets $socks -WaitMs $WaitMs)) {
            $text = [Text.Encoding]::UTF8.GetString($pkt.Data)
            if ($text -match 'ScanDeviceType' -and -not $seen.ContainsKey($pkt.Source)) { $seen[$pkt.Source] = $true; $pkt.Source }
        }
    } catch { }
    finally { Close-PiSockets $socks }
}

# ---------------------------------------------------------------------------------------------
# IPP Get-Printer-Attributes (binary IPP over HTTP)
# ---------------------------------------------------------------------------------------------
function Add-PiIppAttr {
    param($List, [int]$Tag, [string]$Name, [string]$Value)
    $nb = [Text.Encoding]::UTF8.GetBytes($Name)
    $vb = [Text.Encoding]::UTF8.GetBytes($Value)
    $List.Add([byte]$Tag)
    $List.Add([byte]($nb.Length -shr 8)); $List.Add([byte]($nb.Length -band 255)); $List.AddRange($nb)
    $List.Add([byte]($vb.Length -shr 8)); $List.Add([byte]($vb.Length -band 255)); $List.AddRange($vb)
}

function New-PiIppRequest {
    param([string]$PrinterUri, [string[]]$Requested)
    $l = New-Object 'System.Collections.Generic.List[byte]'
    $l.AddRange([byte[]]@(1, 1, 0, 0x0B, 0, 0, 0, 1, 0x01))   # IPP 1.1, Get-Printer-Attributes, request id 1, operation group
    Add-PiIppAttr $l 0x47 'attributes-charset' 'utf-8'
    Add-PiIppAttr $l 0x48 'attributes-natural-language' 'en'
    Add-PiIppAttr $l 0x45 'printer-uri' $PrinterUri
    $first = $true
    foreach ($r in $Requested) {
        if ($first) { Add-PiIppAttr $l 0x44 'requested-attributes' $r; $first = $false }
        else { Add-PiIppAttr $l 0x44 '' $r }
    }
    $l.Add([byte]0x03)
    return ,$l.ToArray()
}

function ConvertFrom-PiIppResponse {
    # Returns @{ Status; Attrs } (Attrs: name -> string[]) or $null when the bytes are not an IPP response.
    param([byte[]]$D)
    try {
        if ($D.Length -lt 9) { return $null }
        $status = Get-PiU16 $D 2
        $attrs = @{}
        $p = 8
        $name = ''
        $depth = 0
        while ($p -lt $D.Length) {
            $tag = [int]$D[$p]
            if ($tag -eq 0x03) { break }
            if ($tag -lt 0x10) { $p++; continue }          # begin-attribute-group tag
            if (($p + 3) -gt $D.Length) { break }
            $nl = Get-PiU16 $D ($p + 1)
            $p += 3
            if (($p + $nl + 2) -gt $D.Length) { break }
            if ($nl -gt 0) { $name = [Text.Encoding]::UTF8.GetString($D, $p, $nl) }
            $p += $nl
            $vl = Get-PiU16 $D $p
            $p += 2
            if (($p + $vl) -gt $D.Length) { break }
            if ($tag -eq 0x34) { $depth++ }
            elseif ($tag -eq 0x37) { if ($depth -gt 0) { $depth-- } }
            elseif ($depth -eq 0) {
                $val = ''
                if ($tag -in 0x21, 0x23) {
                    $n = 0L
                    for ($i = 0; $i -lt $vl; $i++) { $n = ($n * 256) + [int]$D[$p + $i] }
                    $val = [string]$n
                } elseif ($tag -eq 0x22) {
                    $val = [string]($vl -gt 0 -and $D[$p] -ne 0)
                } else {
                    $val = [Text.Encoding]::UTF8.GetString($D, $p, $vl)
                }
                if (-not $attrs.ContainsKey($name)) { $attrs[$name] = @() }
                $attrs[$name] = @($attrs[$name]) + $val
            }
            $p += $vl
        }
        return @{ Status = $status; Attrs = $attrs }
    } catch { return $null }
}

function Get-PiIppAttributes {
    # Tries http://<ip>:631 at /ipp/print, /ipp and /. Returns @{ Path; Uri; Attrs } or $null.
    param([Parameter(Mandatory = $true)][string]$Address, [int]$TimeoutMs = 3000)
    try {
        $pp = Test-PiPortsOpen -Address $Address -Ports @(631) -TimeoutMs 1000
        if (-not $pp['631']) { return $null }
        $requested = @('printer-make-and-model', 'printer-device-id', 'document-format-supported', 'ipp-features-supported',
                       'ipp-versions-supported', 'printer-uri-supported', 'printer-name', 'printer-info')
        foreach ($path in '/ipp/print', '/ipp', '/') {
            $uri = 'ipp://{0}:631{1}' -f $Address, $path
            $body = [byte[]](New-PiIppRequest -PrinterUri $uri -Requested $requested)
            $ms = $null; $resp = $null; $rs = $null
            try {
                $req = [Net.HttpWebRequest]::Create(('http://{0}:631{1}' -f $Address, $path))
                $req.Method = 'POST'
                $req.ContentType = 'application/ipp'
                $req.Timeout = $TimeoutMs
                $req.ReadWriteTimeout = $TimeoutMs
                $req.KeepAlive = $false
                $req.Proxy = $null
                $req.ServicePoint.Expect100Continue = $false
                $req.ContentLength = $body.Length
                $ws = $req.GetRequestStream()
                $ws.Write($body, 0, $body.Length)
                $ws.Close()
                $resp = $req.GetResponse()
                $rs = $resp.GetResponseStream()
                $ms = New-Object IO.MemoryStream
                $rs.CopyTo($ms)
                $parsed = ConvertFrom-PiIppResponse -D $ms.ToArray()
                if ($parsed -and $parsed.Status -lt 0x100 -and $parsed.Attrs.Count -gt 0) {
                    return @{ Path = $path; Uri = $uri; Attrs = $parsed.Attrs }
                }
            } catch { }
            finally {
                if ($rs) { try { $rs.Close() } catch { } }
                if ($resp) { try { $resp.Close() } catch { } }
            }
        }
    } catch { }
    return $null
}

# ---------------------------------------------------------------------------------------------
# eSCL
# ---------------------------------------------------------------------------------------------
function Test-PiEscl {
    # True when http(s)://<ip>/eSCL/ScannerCapabilities answers with scanner capabilities.
    param([Parameter(Mandatory = $true)][string]$Address, [bool]$Port443Open = $false, [int]$TimeoutMs = 2000)
    $schemes = @('http')
    if ($Port443Open) { $schemes += 'https' }
    foreach ($scheme in $schemes) {
        $resp = $null; $sr = $null
        try {
            if ($scheme -eq 'https' -and -not ('PiTrustAll' -as [type])) {
                Add-Type -TypeDefinition 'public static class PiTrustAll { public static readonly System.Net.Security.RemoteCertificateValidationCallback Callback = delegate { return true; }; }'
            }
            $req = [Net.HttpWebRequest]::Create(('{0}://{1}/eSCL/ScannerCapabilities' -f $scheme, $Address))
            $req.Method = 'GET'
            $req.Timeout = $TimeoutMs
            $req.ReadWriteTimeout = $TimeoutMs
            $req.Proxy = $null
            $req.KeepAlive = $false
            if ($scheme -eq 'https') { $req.ServerCertificateValidationCallback = [PiTrustAll]::Callback }
            $resp = $req.GetResponse()
            $sr = New-Object IO.StreamReader($resp.GetResponseStream())
            $text = $sr.ReadToEnd()
            if ($text -match 'ScannerCapabilities') { return $true }
        } catch { }
        finally {
            if ($sr) { try { $sr.Close() } catch { } }
            if ($resp) { try { $resp.Close() } catch { } }
        }
    }
    return $false
}

# ---------------------------------------------------------------------------------------------
# IEEE 1284 device id, vendor and model normalisation
# ---------------------------------------------------------------------------------------------
function Split-PiDeviceId {
    # "MFG:Brother;CMD:PJL,PCL;MDL:MFC-L2750DW;" -> @{ MFG; CMD; MDL; CLS ... }. Long key names are folded to the short ones.
    param([string]$Id)
    $h = @{}
    if (-not $Id) { return $h }
    $clean = ($Id -replace '[\x00-\x1F]', '')
    foreach ($part in $clean.Split(';')) {
        $i = $part.IndexOf(':')
        if ($i -gt 0) {
            $k = $part.Substring(0, $i).Trim().ToUpperInvariant()
            $v = $part.Substring($i + 1).Trim()
            if ($k -eq 'MANUFACTURER') { $k = 'MFG' }
            elseif ($k -eq 'MODEL') { $k = 'MDL' }
            elseif ($k -eq 'COMMAND SET') { $k = 'CMD' }
            elseif ($k -eq 'CLASS') { $k = 'CLS' }
            $h[$k] = $v
        }
    }
    return $h
}

function Get-PiVendorKey {
    # Manufacturer text -> hp | brother | canon | epson | kyocera | other.
    param([string]$Text)
    if (-not $Text) { return 'other' }
    $t = $Text.ToLowerInvariant()
    if ($t -match 'hewlett|(^|[^a-z])hp([^a-z]|$)') { return 'hp' }
    if ($t -match 'brother') { return 'brother' }
    if ($t -match 'canon') { return 'canon' }
    if ($t -match 'epson') { return 'epson' }
    if ($t -match 'kyocera|triumph|utax') { return 'kyocera' }
    return 'other'
}

function ConvertTo-PiModelName {
    # Strips the vendor prefix, a trailing "(...)", "series" and "Printer". "Brother MFC-L2750DW series" -> "MFC-L2750DW".
    param([string]$Raw)
    if (-not $Raw) { return '' }
    $m = $Raw.Trim()
    $prefix = '^(Hewlett[- ]Packard|HP|Brother|Canon|Seiko Epson|Epson|Kyocera Mita|Kyocera|Triumph[- ]Adler|UTAX)(\s+|$)'
    for ($i = 0; $i -lt 2; $i++) {
        $m2 = ([regex]::Replace($m, $prefix, '', 'IgnoreCase')).Trim()
        if ($m2 -eq $m) { break }
        $m = $m2
    }
    for ($i = 0; $i -lt 4; $i++) {
        $m2 = $m
        $m2 = ([regex]::Replace($m2, '\s*\([^)]*\)\s*$', '')).Trim()
        $m2 = ([regex]::Replace($m2, '\s+series$', '', 'IgnoreCase')).Trim()
        $m2 = ([regex]::Replace($m2, '\s+printer$', '', 'IgnoreCase')).Trim()
        if ($m2 -eq $m) { break }
        $m = $m2
    }
    return $m
}

function Test-PiMfpModel {
    # Heuristic: does this model name or device id look like a multifunction device (printer + scanner)?
    param([string]$Model, [string]$DeviceId = '')
    if ($DeviceId -match '(?i)(CMD|COMMAND SET):[^;]*SCAN|CLS:[^;]*MFP|;MFP') { return $true }
    return [bool]($Model -match '(?i)\b(MFC|DCP|MFP|OfficeJet|Envy|Smart Tank|WorkForce|Expression|EcoTank|PIXMA\s+M[GXT]|imageRUNNER|imageCLASS\s+MF|i-SENSYS\s+MF|ECOSYS\s+M|TASKalfa|MF\d{3}|XP-\d|WF-\d)')
}

# ---------------------------------------------------------------------------------------------
# USB printers
# ---------------------------------------------------------------------------------------------
function Get-PiUsbPrinters {
    # Emits one object per present USB printer: InstanceId, FriendlyName, Manufacturer, Model, DeviceId1284.
    # The 1284 string is rebuilt from the USBPRINT enum key (MFG/MDL only; the command sets are not stored there).
    try {
        $devs = @(Get-PnpDevice -PresentOnly -ErrorAction Stop | Where-Object { $_.InstanceId -like 'USBPRINT\*' })
        foreach ($d in $devs) {
            $mfg = ''; $desc = ''
            try {
                $k = Get-ItemProperty -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Enum\' + $d.InstanceId) -ErrorAction Stop
                $mfg = [string](Get-PiProp $k 'Mfg' '')
                $desc = [string](Get-PiProp $k 'DeviceDesc' '')
                if ($desc -match ';') { $desc = $desc.Substring($desc.LastIndexOf(';') + 1) }
            } catch { }
            if ($mfg -match '^@.*;') { $mfg = $mfg.Substring($mfg.LastIndexOf(';') + 1) }
            if (-not $mfg) { $mfg = [string](Get-PiProp $d 'Manufacturer' '') }
            $fn = [string](Get-PiProp $d 'FriendlyName' '')
            if (-not $fn) { $fn = $desc }
            $raw = $fn
            if ($raw -and $mfg -and -not ($raw -match [regex]::Escape($mfg))) { $raw = $mfg + ' ' + $raw }
            $mdl = ConvertTo-PiModelName $raw
            if (-not $mfg) { $mfg = '' }
            [pscustomobject]@{
                InstanceId = [string]$d.InstanceId; FriendlyName = $fn; Manufacturer = $mfg; Model = $mdl
                DeviceId1284 = ('MFG:{0};MDL:{1};' -f $mfg, $mdl)
            }
        }
    } catch { }
}

# ---------------------------------------------------------------------------------------------
# Existing queues, ports and drivers
# ---------------------------------------------------------------------------------------------
function Format-PiDriverVersion {
    param($Raw)
    try {
        $v = [uint64]$Raw
        if ($v -eq 0) { return '' }
        return ('{0}.{1}.{2}.{3}' -f (($v -shr 48) -band 0xFFFF), (($v -shr 32) -band 0xFFFF), (($v -shr 16) -band 0xFFFF), ($v -band 0xFFFF))
    } catch { return [string]$Raw }
}

function Get-PiExistingQueues {
    # Emits one object per print queue: Name, DriverName, PortName, PortType (Wsd|TcpIp|Ipp|Usb|Shared|Other),
    # HostAddress, Shared, IsConnection, ShareName. -ComputerName reads a print server instead of this PC.
    # HostAddress comes from the TCP/IP port; for WSD ports Get-PrinterPort often has no address, so it may be empty.
    param([string]$ComputerName = '')
    $printers = @()
    $ports = @{}
    try {
        if ($ComputerName) {
            $printers = @(Get-Printer -ComputerName $ComputerName -ErrorAction Stop)
            foreach ($p in @(Get-PrinterPort -ComputerName $ComputerName -ErrorAction SilentlyContinue)) { $ports[[string]$p.Name] = $p }
        } else {
            $printers = @(Get-Printer -ErrorAction Stop)
            foreach ($p in @(Get-PrinterPort -ErrorAction SilentlyContinue)) { $ports[[string]$p.Name] = $p }
        }
    } catch { return }
    foreach ($pr in $printers) {
        $pn = [string](Get-PiProp $pr 'PortName' '')
        $pt = $null
        if ($ports.ContainsKey($pn)) { $pt = $ports[$pn] }
        $hostAddr = [string](Get-PiProp $pt 'PrinterHostAddress' '')
        $monitor = [string](Get-PiProp $pt 'PortMonitor' '')
        $isConn = ([string](Get-PiProp $pr 'Type' '') -eq 'Connection')
        $type = 'Other'
        if ($isConn -or $pn -like '\\*') { $type = 'Shared' }
        elseif ($pn -match '^WSD' -or $monitor -match '^WSD') { $type = 'Wsd' }
        elseif ($pn -match '^(USB|DOT4)' -or $monitor -match '(?i)usbmon') { $type = 'Usb' }
        elseif ($pn -match '^(?i)(https?|ipp)s?://') {
            $type = 'Ipp'
            $u = $null
            if ([Uri]::TryCreate($pn, [UriKind]::Absolute, [ref]$u)) { $hostAddr = $u.Host }
        }
        elseif ($hostAddr) { $type = 'TcpIp' }
        [pscustomobject]@{
            Name = [string]$pr.Name; DriverName = [string](Get-PiProp $pr 'DriverName' ''); PortName = $pn
            PortType = $type; HostAddress = $hostAddr
            Shared = [bool](Get-PiProp $pr 'Shared' $false); IsConnection = $isConn
            ShareName = [string](Get-PiProp $pr 'ShareName' '')
        }
    }
}

function Get-PiInstalledDrivers {
    try {
        foreach ($d in @(Get-PrinterDriver -ErrorAction Stop)) {
            [pscustomobject]@{
                Name = [string]$d.Name; Manufacturer = [string](Get-PiProp $d 'Manufacturer' '')
                Version = (Format-PiDriverVersion (Get-PiProp $d 'DriverVersion' 0))
                Environment = [string](Get-PiProp $d 'PrinterEnvironment' '')
            }
        }
    } catch { }
}

Export-ModuleMember -Function Get-PiSnmpValue, ConvertFrom-PiSnmpResponse, New-PiSnmpGet, Get-PiLocalIPv4, Test-PiPortsOpen,
    Find-PiSnmpPrinters, Find-PiMdnsPrinters, Find-PiWsdScanners, Get-PiIppAttributes, Test-PiEscl, Split-PiDeviceId,
    Get-PiVendorKey, ConvertTo-PiModelName, Test-PiMfpModel, Get-PiUsbPrinters, Get-PiExistingQueues, Get-PiInstalledDrivers,
    New-PiIppRequest, ConvertFrom-PiIppResponse, New-PiDnsQuery, ConvertFrom-PiDnsPacket
