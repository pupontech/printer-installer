# Test-Find.ps1 - stage 1 (finding and choosing the printer) without a printer, a scan or a print server.
# Covers: shared print-server queues stay shared (one choice per share path), a scan always shows the picker,
# a whole number is a list choice checked against the list BEFORE any address parsing, a wrong answer re-asks
# with the same list and probes nothing, a named target is used as it is.
# Run: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Find.ps1   (changes nothing on the PC)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$eng = Join-Path $root 'engine'
Import-Module (Join-Path $eng 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $eng 'Discovery.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $eng 'Find.Helpers.psm1') -Force -DisableNameChecking

$script:Pass = 0; $script:Fail = 0
function Check { param([bool]$Ok, [string]$Name)
    if ($Ok) { $script:Pass++; Write-Host ('PASS  ' + $Name) } else { $script:Fail++; Write-Host ('FAIL  ' + $Name) -ForegroundColor Red } }
function Section { param([string]$T) Write-Host ''; Write-Host ('== ' + $T) }

$tmp = Join-Path $env:TEMP ('pi-test-find-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null

function Invoke-Child {
    # Runs a script as a child powershell.exe with the given stdin; returns @{ Code; Out }.
    param([string]$Script, [string[]]$ScriptArgs = @(), [string]$StdIn = '')
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $a = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $Script
    foreach ($x in $ScriptArgs) { if ($x.StartsWith('-')) { $a += ' ' + $x } else { $a += ' "' + $x + '"' } }
    $psi.Arguments = $a; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if ($StdIn) { $p.StandardInput.Write($StdIn) }
    $p.StandardInput.Close()
    if (-not $p.WaitForExit(120000)) { try { $p.Kill() } catch { }; return @{ Code = -99; Out = 'TIMEOUT' } }
    $p.WaitForExit()
    return @{ Code = $p.ExitCode; Out = ($o.Result + $e.Result) }
}
function Count-Of { param([string]$Text, [string]$Needle) return ([regex]::Matches($Text, [regex]::Escape($Needle))).Count }

$pickQ = 'Type the number of the printer to install, or its IP address (S to stop): '
$noneQ = "No printer was found. Type the printer's IP address or name (S to stop): "
$find = Join-Path $eng '1-Find.ps1'

try {
    # -------------------------------------------------------------------------------------------
    Section 'the question texts still match CONTRACTS.md and the window'
    $findText = [IO.File]::ReadAllText($find)
    Check ($findText.Contains($pickQ)) 'PickPrinter text is in 1-Find.ps1 verbatim'
    Check ($findText.Contains($noneQ)) 'NoPrinter text is in 1-Find.ps1 verbatim'

    # -------------------------------------------------------------------------------------------
    Section 'Test-PiTargetText: checked before any address parsing'
    foreach ($ok in @('192.168.1.50', '10.0.0.32', 'printer-office', 'prn01.example.local', '\\srv01\Front Desk', 'usb', 'USB', 'fe80::1')) {
        Check ((Test-PiTargetText $ok).Ok) ('accepted: ' + $ok)
    }
    foreach ($bad in @('3', '0', '12', '10.5', '1.2.3', '1.2.3.4.5', '256.1.1.1', '\\srv01', '\\srv01\', 'two words', '', '   ')) {
        Check (-not (Test-PiTargetText $bad).Ok) ('refused: "' + $bad + '"')
    }

    # -------------------------------------------------------------------------------------------
    Section 'Get-PiPickerAnswer: a whole number is a list choice'
    $r = Get-PiPickerAnswer -Answer '2' -Count 2;  Check ($r.Kind -eq 'Pick' -and $r.Index -eq 1) '2 of 2 -> Pick index 1'
    $r = Get-PiPickerAnswer -Answer '3' -Count 2;  Check ($r.Kind -eq 'OutOfRange' -and $r.Reason -like '*1 to 2*') '3 of 2 -> OutOfRange, says 1 to 2'
    $r = Get-PiPickerAnswer -Answer '0' -Count 2;  Check ($r.Kind -eq 'OutOfRange') '0 -> OutOfRange'
    $r = Get-PiPickerAnswer -Answer '3' -Count 0;  Check ($r.Kind -eq 'Invalid') '3 with nothing listed -> Invalid (not an address)'
    $r = Get-PiPickerAnswer -Answer '10.0.0.9' -Count 2; Check ($r.Kind -eq 'Target') 'dotted IPv4 -> Target'
    $r = Get-PiPickerAnswer -Answer 's' -Count 2;  Check ($r.Kind -eq 'Stop') 'S -> Stop'
    $r = Get-PiPickerAnswer -Answer '' -Count 2;   Check ($r.Kind -eq 'Stop') 'empty (closed) -> Stop'
    $r = Get-PiPickerAnswer -Answer '10.5' -Count 2; Check ($r.Kind -eq 'Invalid') '10.5 -> Invalid, never 10.0.0.5'

    # -------------------------------------------------------------------------------------------
    Section 'print server queues: shared stays shared, one choice per share path'
    $queues = @(
        [pscustomobject]@{ Name = 'Color'; DriverName = 'Brother MFC-L8900CDW series'; PortType = 'TcpIp'; HostAddress = '10.0.0.40'; Shared = $true;  ShareName = 'Color' },
        [pscustomobject]@{ Name = 'Mono';  DriverName = 'Brother MFC-L8900CDW series'; PortType = 'TcpIp'; HostAddress = '10.0.0.40'; Shared = $true;  ShareName = 'Mono' },
        [pscustomobject]@{ Name = 'Lab';   DriverName = 'HP LaserJet Pro M404n';        PortType = 'TcpIp'; HostAddress = '10.0.0.41'; Shared = $false; ShareName = '' },
        [pscustomobject]@{ Name = 'Wsd';   DriverName = 'Canon Generic';                PortType = 'Wsd';   HostAddress = '';          Shared = $false; ShareName = '' }
    )
    $es = @(Get-PiServerQueueEntries -Queues $queues -Server 'SRV01')
    $shared = @($es | Where-Object { $_.Connection -eq 'Shared' })
    Check ($shared.Count -eq 2) 'two shares on one IP -> two Shared choices'
    Check ((@($shared | ForEach-Object { $_.SharePath }) -join '|') -ceq '\\SRV01\Color|\\SRV01\Mono') 'each keeps its exact UNC path'
    Check ((Get-FoundKey $shared[0]) -ne (Get-FoundKey $shared[1])) 'their keys differ, so de-duplication keeps both'
    Check (@($es | Where-Object { $_.Connection -eq 'Network' -and $_.Address -eq '10.0.0.40' }).Count -eq 0) 'a shared queue does NOT turn into the printer IP'
    Check (@($es | Where-Object { $_.Connection -eq 'Network' -and $_.Address -eq '10.0.0.41' }).Count -eq 1) 'an unshared TCP/IP queue still gives a network choice'
    Check ($es.Count -eq 3) 'an unshared queue without a TCP/IP address gives nothing'
    Check ($shared[0].Model -eq 'MFC-L8900CDW') 'model name cleaned from the driver name'
    $scanNet = New-FoundEntry -Connection 'Network' -Address '10.0.0.40' -Model 'MFC-L8900CDW' -Sources @('Snmp')
    Check ((Get-FoundKey $scanNet) -ne (Get-FoundKey $shared[0])) 'the same device found by the scan stays a separate network choice'

    # -------------------------------------------------------------------------------------------
    Section 'the picker loop (child process, answers on stdin)'
    $driver = Join-Path $tmp 'driver.ps1'
    $driverText = @'
param([string]$Engine, [string]$Run, [string]$LabelsCsv)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Engine 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Engine 'Find.Helpers.psm1') -Force -DisableNameChecking
$null = Initialize-PiRun -RunRoot $Run
$labels = @()
if ($LabelsCsv) { $labels = @($LabelsCsv.Split('|')) }
$r = Invoke-PiPrinterChoice -Labels $labels -PickQuestion 'Type the number of the printer to install, or its IP address (S to stop): ' -NoneQuestion "No printer was found. Type the printer's IP address or name (S to stop): "
$idx = ''; $txt = ''
if ($r.ContainsKey('Index')) { $idx = [string]$r.Index }
if ($r.ContainsKey('Text')) { $txt = [string]$r.Text }
Write-Host ('RESULT|' + $r.Kind + '|' + $idx + '|' + $txt)
'@
    [IO.File]::WriteAllText($driver, $driverText, (New-Object Text.UTF8Encoding $false))
    $two = 'Brother NC-9300h   (network, 10.0.0.32)|Brother QL-700   (USB)'

    $ch = Invoke-Child $driver @('-Engine', $eng, '-Run', (Join-Path $tmp 'loop1'), '-LabelsCsv', $two) "3`r`n2`r`n"
    Check ($ch.Out -match 'RESULT\|Pick\|1\|') 'typing 3 then clicking box 2 -> Pick index 1'
    Check ((Count-Of $ch.Out 'Printers found:') -eq 2) 'after the wrong number the list is printed again'
    Check ((Count-Of $ch.Out '  2. Brother QL-700   (USB)') -eq 2) 'the re-printed list is the same list (the window rebuilds its boxes from it)'
    Check ((Count-Of $ch.Out $pickQ.TrimEnd()) -eq 2) 'the PickPrinter question is asked again, verbatim'
    Check ($ch.Out -like '*There is no printer number 3*1 to 2*') 'the reason names the valid range'
    Check ($ch.Out -notmatch '(?<![\d.])0\.0\.0\.3(?!\d)') 'no address was made out of 3 (0.0.0.3 never appears)'

    $ch = Invoke-Child $driver @('-Engine', $eng, '-Run', (Join-Path $tmp 'loop2'), '-LabelsCsv', 'Brother QL-700   (USB)') "1`r`n"
    Check ($ch.Out -match 'RESULT\|Pick\|0\|' -and (Count-Of $ch.Out 'Printers found:') -eq 1) 'one printer listed: the picker is shown and 1 picks it'

    $ch = Invoke-Child $driver @('-Engine', $eng, '-Run', (Join-Path $tmp 'loop3'), '-LabelsCsv', 'Brother QL-700   (USB)') "10.0.0.77`r`n"
    Check ($ch.Out -match 'RESULT\|Target\|\|10\.0\.0\.77') 'one printer listed: an IP can be typed instead'

    $ch = Invoke-Child $driver @('-Engine', $eng, '-Run', (Join-Path $tmp 'loop4'), '-LabelsCsv', $two) "S`r`n"
    Check ($ch.Out -match 'RESULT\|Stop\|') 'S -> Stop'

    $ch = Invoke-Child $driver @('-Engine', $eng, '-Run', (Join-Path $tmp 'loop5'), '-LabelsCsv', $two) ''
    Check ($ch.Out -match 'RESULT\|Stop\|') 'no answer at all (stdin closed) -> Stop, no endless loop'

    $ch = Invoke-Child $driver @('-Engine', $eng, '-Run', (Join-Path $tmp 'loop6'), '-LabelsCsv', '') "3`r`n10.0.0.250`r`n"
    Check ($ch.Out -match 'RESULT\|Target\|\|10\.0\.0\.250') 'nothing listed: 3 is refused, then a dotted IPv4 goes through'
    Check ((Count-Of $ch.Out $noneQ.TrimEnd()) -eq 2) 'nothing listed: the NoPrinter question is asked again'

    # -------------------------------------------------------------------------------------------
    Section '1-Find end to end (no scan: -NoScan or -Target)'
    $run = Join-Path $tmp 'find-noscan'
    $ch = Invoke-Child $find @('-RunRoot', $run, '-NoScan') "3`r`n127.0.0.1`r`n"
    $found = Read-PiJson -Path (Join-Path $run 'found.json')
    Check ($ch.Code -eq 0) ('-NoScan, typed 3 then 127.0.0.1 -> exit 0 (' + $ch.Code + ')')
    Check ($null -ne $found -and [int]$found.Selected -eq 0 -and @($found.Printers)[0].Address -eq '127.0.0.1') 'found.json selects 127.0.0.1'
    $log = [IO.File]::ReadAllText((Join-Path $run 'run.log'))
    Check ($log -notmatch '(?m)\] 3 (did not answer|answers on)' -and $log -notmatch '(?<![\d.])0\.0\.0\.3(?!\d)') 'the bad answer 3 was never probed'

    $run = Join-Path $tmp 'find-stop'
    $ch = Invoke-Child $find @('-RunRoot', $run, '-NoScan') "S`r`n"
    Check ($ch.Code -eq 4 -and -not (Test-Path (Join-Path $run 'found.json'))) 'S -> exit 4 (NeedsInput), no found.json, nothing goes on'

    $run = Join-Path $tmp 'find-target'
    $ch = Invoke-Child $find @('-RunRoot', $run, '-Target', '127.0.0.1') ''
    $found = Read-PiJson -Path (Join-Path $run 'found.json')
    Check ($ch.Code -eq 0 -and $null -ne $found -and [int]$found.Selected -eq 0) 'a named IP target goes through with no picker'
    Check ($ch.Out -notmatch 'Target given|Sources|\[Snmp\]|\[Mdns\]|found.json' -and $ch.Out -match 'Using ') 'console text says what was chosen in words, no sources or file names'
    Check ($ch.Out -notlike '*Printers found:*' -and $ch.Out -notlike ('*' + $pickQ.TrimEnd() + '*')) 'no question was asked for a named target'

    $run = Join-Path $tmp 'find-share'
    $ch = Invoke-Child $find @('-RunRoot', $run, '-Target', '\\SRV01\Front Desk') ''
    $found = Read-PiJson -Path (Join-Path $run 'found.json')
    Check ($ch.Code -eq 0 -and $null -ne $found -and @($found.Printers)[0].Connection -eq 'Shared' -and @($found.Printers)[0].SharePath -ceq '\\SRV01\Front Desk') 'a named share keeps its exact UNC path in found.json'

    $run = Join-Path $tmp 'find-badtarget'
    $ch = Invoke-Child $find @('-RunRoot', $run, '-Target', '3') ''
    Check ($ch.Code -eq 2 -and $ch.Out -like '*is a number, not an address*') '-Target 3 -> exit 2 (BadInput), never 0.0.0.3'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ('{0} passed, {1} failed' -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
