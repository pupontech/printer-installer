# Find.Helpers.psm1 - choosing the printer in stage 1 (1-Find.ps1). No network, no PC changes, so it can be
# tested on its own (tests\Test-Find.ps1). Contract: ..\CONTRACTS.md (Prompts PickPrinter / NoPrinter).
# PowerShell 5.1, pure ASCII, no BOM.
Set-StrictMode -Version 2.0

function New-FoundEntry {
    param([string]$Connection, [string]$Address = '', [string]$HostName = '', [string]$SharePath = '',
          [string]$UsbInstanceId = '', [string]$Manufacturer = '', [string]$Model = '', [string[]]$Sources = @())
    $id = ''
    if ($Connection -eq 'Network') { $id = 'net-' + $(if ($Address) { $Address } else { $HostName }) }
    elseif ($Connection -eq 'Shared') { $id = 'shared-' + ($SharePath -replace '[^A-Za-z0-9]+', '-').Trim('-') }
    else { $id = 'usb-' + $(if ($UsbInstanceId) { ($UsbInstanceId -replace '[^A-Za-z0-9]+', '-').Trim('-') } else { 'unplugged' }) }
    return [pscustomobject]@{
        Id = $id; Connection = $Connection; Address = $Address; HostName = $HostName; SharePath = $SharePath
        UsbInstanceId = $UsbInstanceId; Manufacturer = $Manufacturer; Model = $Model; Sources = @($Sources)
    }
}

function Get-FoundKey {
    # De-duplication key: address (network), share path (shared, so \\srv\Color and \\srv\Mono stay apart) or
    # USB instance id.
    param($E)
    if ($E.Connection -eq 'Network') { return ('net|' + $(if ($E.Address) { $E.Address } else { $E.HostName }).ToLowerInvariant()) }
    if ($E.Connection -eq 'Shared') { return ('shared|' + $E.SharePath.ToLowerInvariant()) }
    return ('usb|' + $E.UsbInstanceId.ToLowerInvariant())
}

function Get-PiServerQueueEntries {
    # Turns a print server's queues (Get-PiExistingQueues -ComputerName) into found entries.
    # A SHARED queue is one Shared choice per share path (\\srv\Color and \\srv\Mono may print to the same
    # device and are still different choices), even when the server reaches the printer over a TCP/IP port: on
    # a site where PCs may only print through the server, that IP must not replace the share. Only an UNSHARED
    # queue with a TCP/IP port gives a Network choice. A network choice the scan found separately stays as well;
    # the picker shows each route under the printer name. Needs ConvertTo-PiModelName (Discovery.psm1) loaded.
    param([object[]]$Queues = @(), [Parameter(Mandatory = $true)][string]$Server)
    foreach ($q in @($Queues)) {
        if ($null -eq $q) { continue }
        $model = ConvertTo-PiModelName ([string](Get-PiProp $q 'DriverName' ''))
        $share = [string](Get-PiProp $q 'ShareName' '')
        if ((Get-PiProp $q 'Shared' $false) -and $share) {
            New-FoundEntry -Connection 'Shared' -HostName $Server -SharePath ('\\{0}\{1}' -f $Server, $share) -Model $model -Sources @('PrintServer')
        } elseif ((Get-PiProp $q 'PortType' '') -eq 'TcpIp' -and (Get-PiProp $q 'HostAddress' '')) {
            New-FoundEntry -Connection 'Network' -Address ([string](Get-PiProp $q 'HostAddress' '')) -Model $model -Sources @('PrintServer')
        }
    }
}

function Test-PiTargetText {
    # Is a typed or given target something 1-Find can look up? Checked BEFORE any address parsing or probing,
    # because [Net.IPAddress] reads "3" as 0.0.0.3 and "10.5" as 10.0.0.5.
    # Accepts: "usb", \\server\queue, a dotted IPv4 address (4 parts, 0-255), an IPv6 address, a host name.
    # Returns @{ Ok; Reason }.
    param([string]$Text)
    $t = ''
    if ($null -ne $Text) { $t = $Text.Trim() }
    if (-not $t) { return @{ Ok = $false; Reason = 'Nothing was typed.' } }
    if ($t -ieq 'usb') { return @{ Ok = $true; Reason = '' } }
    if ($t.StartsWith('\\')) {
        if ($t -match '^\\\\[^\\/\s]+\\[^\\]+$') { return @{ Ok = $true; Reason = '' } }
        return @{ Ok = $false; Reason = ('"{0}" is not a shared printer path. Use \\server\printer.' -f $t) }
    }
    if ($t -match '^\d+$') {
        return @{ Ok = $false; Reason = ('"{0}" is a number, not an address. Type a full IP address such as 192.168.1.50.' -f $t) }
    }
    if ($t -match '^[\d.]+$') {
        $parts = $t.Split('.')
        $good = ($parts.Count -eq 4)
        if ($good) { foreach ($p in $parts) { $n = 0; if (-not ($p -match '^\d{1,3}$') -or -not [int]::TryParse($p, [ref]$n) -or $n -gt 255) { $good = $false } } }
        if ($good) { return @{ Ok = $true; Reason = '' } }
        return @{ Ok = $false; Reason = ('"{0}" is not a complete IP address. It needs four numbers, such as 192.168.1.50.' -f $t) }
    }
    if ($t.Contains(':')) {
        $ip = $null
        if ([Net.IPAddress]::TryParse($t, [ref]$ip) -and $ip.AddressFamily -eq 'InterNetworkV6') { return @{ Ok = $true; Reason = '' } }
        return @{ Ok = $false; Reason = ('"{0}" is not a valid address.' -f $t) }
    }
    if ($t -match '^[A-Za-z0-9]([A-Za-z0-9-]{0,62})(\.[A-Za-z0-9]([A-Za-z0-9-]{0,62}))*\.?$' -and $t.Length -le 253) {
        return @{ Ok = $true; Reason = '' }
    }
    return @{ Ok = $false; Reason = ('"{0}" is not an IP address or a printer name.' -f $t) }
}

function Get-PiPickerAnswer {
    # Classifies one answer to the printer question. $Count = how many printers are listed (0 = none listed).
    # Kind: Stop | Pick (Index, 0-based) | OutOfRange | Target | Invalid; Reason = text to show for the last two.
    # A whole number always means a list choice, and is checked against the list BEFORE anything else.
    param([string]$Answer, [int]$Count)
    $a = ''
    if ($null -ne $Answer) { $a = $Answer.Trim() }
    if (-not $a -or $a -ieq 's') { return @{ Kind = 'Stop'; Index = -1; Reason = '' } }
    if ($a -match '^\d+$') {
        if ($Count -le 0) {
            return @{ Kind = 'Invalid'; Index = -1; Reason = ('"{0}" is a number, not an address. Type a full IP address such as 192.168.1.50.' -f $a) }
        }
        $n = 0
        if ([int]::TryParse($a, [ref]$n) -and $n -ge 1 -and $n -le $Count) { return @{ Kind = 'Pick'; Index = ($n - 1); Reason = '' } }
        $range = '1'
        if ($Count -gt 1) { $range = '1 to ' + $Count }
        return @{ Kind = 'OutOfRange'; Index = -1; Reason = ('There is no printer number {0}. Choose {1}, or type an IP address.' -f $a, $range) }
    }
    $v = Test-PiTargetText $a
    if ($v.Ok) { return @{ Kind = 'Target'; Index = -1; Reason = '' } }
    return @{ Kind = 'Invalid'; Index = -1; Reason = $v.Reason }
}

function Invoke-PiPrinterChoice {
    # Asks until the answer is usable. $Labels = one line per printer listed (may be empty).
    # With printers: prints the numbered list, then PickPrinter. A wrong answer prints the reason, then the SAME
    # list and question again (the window builds its boxes from the last list printed), with no new scan and
    # no probe of the bad answer. Without printers: NoPrinter, repeated the same way.
    # The exact question texts come from 1-Find.ps1 (CONTRACTS.md Prompts; the window matches them byte for byte).
    # Returns @{ Kind = 'Stop' } | @{ Kind = 'Pick'; Index } | @{ Kind = 'Target'; Text }.
    param([string[]]$Labels = @(),
          [Parameter(Mandatory = $true)][string]$PickQuestion,
          [Parameter(Mandatory = $true)][string]$NoneQuestion)
    $list = @($Labels | Where-Object { $_ })
    while ($true) {
        if ($list.Count -gt 0) {
            Write-Host ''
            Write-Host 'Printers found:'
            for ($i = 0; $i -lt $list.Count; $i++) { Write-Host ('{0,3}. {1}' -f ($i + 1), $list[$i]) }
            Write-Host ''
            $ans = Read-PiAnswer -Question $PickQuestion
        } else {
            Write-Host ''
            $ans = Read-PiAnswer -Question $NoneQuestion
        }
        $r = Get-PiPickerAnswer -Answer $ans -Count $list.Count
        switch ($r.Kind) {
            'Stop' { return @{ Kind = 'Stop' } }
            'Pick' { return @{ Kind = 'Pick'; Index = $r.Index } }
            'Target' { return @{ Kind = 'Target'; Text = $ans.Trim() } }
            default { Write-PiLog $r.Reason -Level Warn -Show }
        }
    }
}

Export-ModuleMember -Function New-FoundEntry, Get-FoundKey, Get-PiServerQueueEntries, Test-PiTargetText, Get-PiPickerAnswer, Invoke-PiPrinterChoice
