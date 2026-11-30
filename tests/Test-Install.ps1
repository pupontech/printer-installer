# Test-Install.ps1 - tests for stages 5-9, Undo, Apply-Recipe and Recipe.psm1. Changes nothing on this PC:
# the OS command layer is replaced with an in-memory fake, stage scripts run against fixtures or stubs in %TEMP%.
# Run with: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Test-Install.ps1
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$tool = Split-Path -Parent $here
$eng = Join-Path $tool 'engine'
$fx = Join-Path $here 'fixtures\install'
Import-Module (Join-Path $eng 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $eng 'Recipe.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $eng 'Install.Helpers.psm1') -Force -DisableNameChecking

$script:Pass = 0; $script:Fail = 0
function Check {
    param([bool]$Cond, [string]$Name)
    if ($Cond) { $script:Pass++; Write-Host ('PASS  ' + $Name) -ForegroundColor Green }
    else { $script:Fail++; Write-Host ('FAIL  ' + $Name) -ForegroundColor Red }
}
function Section { param([string]$T) Write-Host ''; Write-Host ('== ' + $T) -ForegroundColor Cyan }

$tmpRoot = Join-Path $env:TEMP ('pi-test-install-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null

function New-Run {
    param([string]$Name)
    $r = Join-Path $tmpRoot $Name
    New-Item -ItemType Directory -Path $r -Force | Out-Null
    [void](Initialize-PiRun -RunRoot $r)
    return $r
}
function Put-File {
    param([string]$Run, [string]$Rel, [string]$Text = 'x')
    $p = Join-Path $Run $Rel
    New-Item -ItemType Directory -Path (Split-Path -Parent $p) -Force | Out-Null
    [IO.File]::WriteAllText($p, $Text)
}
function Fx { param([string]$Name) return (Read-PiJson -Path (Join-Path $fx $Name)) }

# ---------------------------------------------------------------------------------------------
# in-memory fake of the OS command layer
# ---------------------------------------------------------------------------------------------
function New-FakeOs {
    $f = @{
        Printers = New-Object Collections.ArrayList; Ports = New-Object Collections.ArrayList; Drivers = New-Object Collections.ArrayList
        Store = New-Object Collections.ArrayList; Conn = New-Object Collections.ArrayList; Uninstall = New-Object Collections.ArrayList
        Usb = New-Object Collections.ArrayList; UsbQueues = New-Object Collections.ArrayList; Calls = New-Object Collections.ArrayList
        Answers = New-Object Collections.ArrayList; User = 'PC1\Student'; LastUser = ''; UserTaskOk = $true; PlugIn = $true
        Config = @{ PaperSize = 'Letter'; DuplexingMode = 'OneSided' }; Jobs = @(); Status = 'Normal'; Scanners = @()
    }
    $ov = @{}
    $log = { param($m) [void]$f.Calls.Add($m) }
    $ov['GetPrinter'] = { param($a) foreach ($p in $f.Printers) { if ($p.Name -ieq $a.Name) { return $p } } return $null }.GetNewClosure()
    $ov['GetPrinters'] = { param($a) foreach ($p in $f.Printers) { $p } }.GetNewClosure()
    $ov['GetDriverNames'] = { param($a) foreach ($d in $f.Drivers) { $d } }.GetNewClosure()
    $ov['GetPort'] = { param($a) return [bool]($f.Ports -contains $a.Name) }.GetNewClosure()
    $ov['GetDriverStoreNames'] = { param($a) foreach ($d in $f.Store) { $d } }.GetNewClosure()
    $ov['StageInf'] = {
        param($a)
        $pub = 'oem99.inf'; if ([IO.Path]::GetFileName($a.Inf) -ieq 'BRSCAN.INF') { $pub = 'oem100.inf' }
        [void]$f.Calls.Add('StageInf ' + [IO.Path]::GetFileName($a.Inf))
        if ($f.Store -notcontains $pub) { [void]$f.Store.Add($pub) }
        return [pscustomobject]@{ ExitCode = 0; Output = "Driver package added successfully.`r`nPublished Name:         $pub" }
    }.GetNewClosure()
    $ov['AddPrinterDriver'] = { param($a) [void]$f.Calls.Add('AddPrinterDriver ' + $a.Name); [void]$f.Drivers.Add($a.Name) }.GetNewClosure()
    $ov['AddTcpIpPort'] = { param($a) [void]$f.Calls.Add(('AddTcpIpPort {0} {1} {2} {3}' -f $a.Name, $a.Address, $a.PortNumber, $a.Protocol)); [void]$f.Ports.Add($a.Name) }.GetNewClosure()
    $ov['SetPortSnmp'] = { param($a) [void]$f.Calls.Add('SetPortSnmp ' + $a.Name + ' ' + $a.Enabled); return $false }.GetNewClosure()
    $ov['AddPrinter'] = { param($a) [void]$f.Calls.Add('AddPrinter ' + $a.Name); [void]$f.Printers.Add([pscustomobject]@{ Name = $a.Name; DriverName = $a.DriverName; PortName = $a.PortName; PrinterStatus = 'Normal' }) }.GetNewClosure()
    $ov['AddIppPrinter'] = {
        param($a) [void]$f.Calls.Add('AddIppPrinter ' + $a.Name + ' ' + $a.Uri)
        if ($f.Drivers -notcontains 'Microsoft IPP Class Driver') { [void]$f.Drivers.Add('Microsoft IPP Class Driver') }
        [void]$f.Printers.Add([pscustomobject]@{ Name = $a.Name; DriverName = 'Microsoft IPP Class Driver'; PortName = 'IPP_x'; PrinterStatus = 'Normal' })
    }.GetNewClosure()
    $ov['RemovePrinter'] = {
        param($a) [void]$f.Calls.Add('RemovePrinter ' + $a.Name)
        foreach ($p in @($f.Printers)) { if ($p.Name -ieq $a.Name) { $f.Printers.Remove($p) } }
    }.GetNewClosure()
    $ov['RenamePrinter'] = { param($a) [void]$f.Calls.Add('RenamePrinter ' + $a.Name + ' -> ' + $a.NewName); foreach ($p in $f.Printers) { if ($p.Name -ieq $a.Name) { $p.Name = $a.NewName } } }.GetNewClosure()
    $ov['RemovePort'] = { param($a) [void]$f.Calls.Add('RemovePort ' + $a.Name); $f.Ports.Remove($a.Name) }.GetNewClosure()
    $ov['RemovePrinterDriver'] = { param($a) [void]$f.Calls.Add('RemovePrinterDriver ' + $a.Name); $f.Drivers.Remove($a.Name) }.GetNewClosure()
    $ov['DeleteDriverStore'] = { param($a) [void]$f.Calls.Add('DeleteDriverStore ' + $a.Name); $f.Store.Remove($a.Name.ToLowerInvariant()); return [pscustomobject]@{ ExitCode = 0; Output = '' } }.GetNewClosure()
    $ov['GetMachineConnection'] = { param($a) return [bool]($f.Conn -contains $a.Path) }.GetNewClosure()
    $ov['AddConnectionAsAdmin'] = {
        param($a) [void]$f.Calls.Add('AddConnectionAsAdmin ' + $a.Path)
        if ($f.Drivers -notcontains 'Server Driver') { [void]$f.Drivers.Add('Server Driver') }
        [void]$f.Printers.Add([pscustomobject]@{ Name = $a.Path; DriverName = 'Server Driver'; PortName = $a.Path; PrinterStatus = 'Normal' })
    }.GetNewClosure()
    $ov['PrintUiGa'] = { param($a) [void]$f.Calls.Add('PrintUiGa ' + $a.Path); [void]$f.Conn.Add($a.Path); return 0 }.GetNewClosure()
    $ov['PrintUiGd'] = { param($a) [void]$f.Calls.Add('PrintUiGd ' + $a.Path); $f.Conn.Remove($a.Path); return 0 }.GetNewClosure()
    $ov['RestartSpooler'] = { param($a) [void]$f.Calls.Add('RestartSpooler') }.GetNewClosure()
    $ov['GetUninstallEntries'] = { param($a) foreach ($u in $f.Uninstall) { $u } }.GetNewClosure()
    $ov['RunProcess'] = {
        param($a) [void]$f.Calls.Add(('RunProcess {0} | {1} | interactive={2}' -f [IO.Path]::GetFileName($a.File), $a.Args, $a.Interactive))
        [void]$f.Uninstall.Add([pscustomobject]@{ Key = 'K1'; DisplayName = 'Vendor Suite'; UninstallString = 'C:\vendor\unins.exe /s' })
        return 0
    }.GetNewClosure()
    $ov['RunUninstall'] = { param($a) [void]$f.Calls.Add('RunUninstall ' + $a.UninstallString); return 0 }.GetNewClosure()
    $ov['GetUsbPrintDevices'] = { param($a) foreach ($u in $f.Usb) { $u } }.GetNewClosure()
    $ov['GetUsbQueues'] = { param($a) foreach ($u in $f.UsbQueues) { $u } }.GetNewClosure()
    $ov['GetUsbPorts'] = { param($a) 'USB001' }.GetNewClosure()
    $ov['Ask'] = {
        param($a)
        [void]$f.Calls.Add('Ask ' + $a.Question)
        $ans = ''
        if ($f.Answers.Count -gt 0) { $ans = [string]$f.Answers[0]; $f.Answers.RemoveAt(0) }
        if ($a.Question -like "Plug in*" -and $ans -ine 'S' -and $f.PlugIn) {
            [void]$f.Usb.Add([pscustomobject]@{ Name = 'Brother MFC-L2750DW series'; InstanceId = 'USBPRINT\X' })
            [void]$f.UsbQueues.Add([pscustomobject]@{ Name = 'Brother MFC-L2750DW series'; DriverName = 'Brother MFC-L2750DW series'; PortName = 'USB001' })
            [void]$f.Printers.Add([pscustomobject]@{ Name = 'Brother MFC-L2750DW series'; DriverName = 'Brother MFC-L2750DW series'; PortName = 'USB001'; PrinterStatus = 'Normal' })
        }
        return $ans
    }.GetNewClosure()
    $ov['Sleep'] = { param($a) }.GetNewClosure()
    $ov['GetPrintConfiguration'] = { param($a) return [pscustomobject]@{ PaperSize = $f.Config.PaperSize; DuplexingMode = $f.Config.DuplexingMode } }.GetNewClosure()
    $ov['SetPrintConfiguration'] = { param($a) [void]$f.Calls.Add(('SetPrintConfiguration {0} paper={1} duplex={2}' -f $a.Queue, $a.PaperSize, $a.DuplexingMode)) }.GetNewClosure()
    $ov['GetSignedInUser'] = { param($a) return $f.User }.GetNewClosure()
    $ov['GetLastLoggedOnUser'] = { param($a) return $f.LastUser }.GetNewClosure()
    $ov['RunUserTask'] = { param($a) [void]$f.Calls.Add('RunUserTask ' + $a.User); return [pscustomobject]@{ Ok = $f.UserTaskOk; Message = 'boom' } }.GetNewClosure()
    $ov['RegisterLogonTask'] = { param($a) [void]$f.Calls.Add('RegisterLogonTask ' + $a.User) }.GetNewClosure()
    $ov['UnregisterTask'] = { param($a) [void]$f.Calls.Add('UnregisterTask ' + $a.Name) }.GetNewClosure()
    $ov['GetPrintJobs'] = {
        param($a)
        if ($f.Jobs.Count -gt 0) { $j = $f.Jobs[0]; $f.Jobs = @($f.Jobs | Select-Object -Skip 1); if ($j) { $j } }
    }.GetNewClosure()
    $ov['GetPrinterStatus'] = { param($a) return $f.Status }.GetNewClosure()
    $ov['GetScannerNames'] = { param($a) foreach ($s in $f.Scanners) { $s } }.GetNewClosure()
    Clear-PiOsOverride
    Set-PiOsOverride -Overrides $ov
    return $f
}
function Calls { param($f) return @($f.Calls.ToArray()) }

$plan = Fx 'plan-all.json'; $devNet = Fx 'device-network.json'; $devUsb = Fx 'device-usb.json'
$devShared = Fx 'device-shared.json'; $devLpr = Fx 'device-lpr.json'; $pc = Fx 'pc.json'; $getAll = Fx 'get-all.json'
$qn = 'Brother MFC-L2750DW (10.0.0.50)'

# ---------------------------------------------------------------------------------------------
Section 'step building (6-Install)'
$b0 = New-PiInstallSteps -Plan $plan -Attempt 0 -Get $getAll -Device $devNet -Pc $pc -QueueName $qn
Check ((@($b0.Steps | ForEach-Object { $_.Kind }) -join ',') -eq 'StageInf,AddDriver,AddTcpIpPort,AddPrinter,StageInf') 'network INF: StageInf, AddDriver, AddTcpIpPort, AddPrinter, scan StageInf'
$portStep = @($b0.Steps | Where-Object { $_.Kind -eq 'AddTcpIpPort' })[0]
Check ($portStep.PortNumber -eq 9100 -and $portStep.Protocol -eq 'Raw' -and $portStep.Name -eq 'IP_10.0.0.50' -and -not $portStep.SnmpEnabled) 'network INF: raw 9100, port IP_<addr>, SNMP off'
Check (@($b0.Steps | Where-Object { ([string](Get-PiProp $_ 'Name' '')) -match 'WSD' -or ([string](Get-PiProp $_ 'PortName' '')) -match 'WSD' }).Count -eq 0) 'no WSD port anywhere in the steps'
Check ($b0.Queue -eq $qn -and (@($b0.Requirements.Architecture) -join ',') -eq 'x64') 'requirements: x64 only, queue name carried'

$b1 = New-PiInstallSteps -Plan $plan -Attempt 1 -Get $getAll -Device $devNet -Pc $pc -QueueName 'Brother IPP'
Check ((@($b1.Steps | ForEach-Object { $_.Kind }) -join ',') -eq 'AddIppPrinter') 'IPP: one AddIppPrinter step (driverless scan adds nothing)'
Check ($b1.Steps[0].Uri -eq 'ipp://10.0.0.50/ipp/print' -and $b1.Requirements.IppOnly) 'IPP: uri from device.Ipp, IppOnly set'

$b2 = New-PiInstallSteps -Plan $plan -Attempt 2 -Get $getAll -Device $devShared -Pc $pc -QueueName 'ignored'
Check ((@($b2.Steps | ForEach-Object { $_.Kind }) -join ',') -eq 'AddConnection' -and $b2.Steps[0].Path -eq '\\srv1\Brother' -and $b2.Queue -eq '\\srv1\Brother') 'shared: one AddConnection, the queue is the path'
Check ($b2.Requirements.NeedsReachable -eq 'srv1') 'shared: NeedsReachable = the print server'

$b3 = New-PiInstallSteps -Plan $plan -Attempt 3 -Get $getAll -Device $devNet -Pc $pc -QueueName $qn
Check ((@($b3.Steps | ForEach-Object { $_.Kind }) -join ',') -eq 'RunInstaller' -and $b3.Steps[0].Interactive -eq $true -and $b3.Requirements.Interactive) 'suite: RunInstaller only, interactive (Silent false)'
Check ($b3.Queue -eq '') 'suite without a driver name: queue found later by address'

$b4 = New-PiInstallSteps -Plan $plan -Attempt 4 -Get $getAll -Device $devNet -Pc $pc -QueueName $qn
Check ((@($b4.Steps | ForEach-Object { $_.Kind }) -join ',') -eq 'RunInstaller,AddTcpIpPort,AddPrinter' -and $b4.Steps[0].Args -eq '/s' -and $b4.Steps[0].Interactive -eq $false) 'universal exe: silent RunInstaller, then port and queue'

$b5 = New-PiInstallSteps -Plan $plan -Attempt 5 -Get $getAll -Device $devUsb -Pc $pc -QueueName 'Brother MFC-L2750DW (USB)'
Check ((@($b5.Steps | ForEach-Object { $_.Kind }) -join ',') -eq 'StageInf,AddDriver,WaitUsbDevice') 'USB: StageInf, AddDriver, WaitUsbDevice (no port, no AddPrinter)'
Check ($b5.Steps[2].QueueName -eq 'Brother MFC-L2750DW (USB)' -and $b5.Steps[2].Model -eq 'MFC-L2750DW') 'USB: wait step carries queue name and model'

$b6 = New-PiInstallSteps -Plan $plan -Attempt 5 -Get $getAll -Device $devLpr -Pc $pc -QueueName 'Q'
$lpr = @($b6.Steps | Where-Object { $_.Kind -eq 'AddTcpIpPort' })[0]
Check ($lpr.Protocol -eq 'Lpr' -and $lpr.PortNumber -eq 515 -and $lpr.Name -eq 'LPR_10.0.0.51') 'LPR 515 only when 9100 is closed and 515 open'

$threw = $false
try { [void](New-PiInstallSteps -Plan $plan -Attempt 0 -Get (Fx 'plan-all.json') -Device $devNet -Pc $pc -QueueName $qn) } catch { $threw = $true }
Check $threw 'a get result without the INF makes step building fail (attempt cannot proceed)'

# ---------------------------------------------------------------------------------------------
Section 'Recipe.psm1: each step kind -> expected commands'
$f = New-FakeOs
$run = New-Run 'steps1'
Put-File $run 'package\attempt-0\net-inf\x64\BRPRI.INF' 'inf'
Put-File $run 'package\attempt-0\net-scan-inf\BRSCAN.INF' 'inf'
$res = Invoke-PiRecipeSteps -Steps $b0.Steps -BaseDir $run -RunRoot $run -Attempt 0
Check ($res.Status -eq 'Ok') 'network install steps run OK'
$c = @(Calls $f)
Check (($c -join '|') -eq 'StageInf BRPRI.INF|AddPrinterDriver Brother MFC-L2750DW series|AddTcpIpPort IP_10.0.0.50 10.0.0.50 9100 Raw|SetPortSnmp IP_10.0.0.50 False|AddPrinter Brother MFC-L2750DW (10.0.0.50)|StageInf BRSCAN.INF') 'command calls in the expected order'
$created = @(Get-PiCreated -RunRoot $run)
Check ((@($created | ForEach-Object { $_.Kind }) -join ',') -eq 'DriverStore,PrinterDriver,Port,Queue,DriverStore') 'created.json items recorded in order'
Check ($created[0].Name -eq 'oem99.inf' -and $created[4].Name -eq 'oem100.inf' -and $created[0].Attempt -eq 0) 'DriverStore names parsed from pnputil output (oemNN.inf)'
$n1 = $f.Calls.Count; $cc1 = @(Get-PiCreated -RunRoot $run).Count
$res2 = Invoke-PiRecipeSteps -Steps $b0.Steps -BaseDir $run -RunRoot $run -Attempt 0
$new = @(Calls $f | Select-Object -Skip $n1)
Check ($res2.Status -eq 'Ok' -and @(Get-PiCreated -RunRoot $run).Count -eq $cc1) 'second run: already exists -> nothing new recorded'
Check (@($new | Where-Object { $_ -match '^(AddPrinterDriver|AddTcpIpPort|AddPrinter) ' }).Count -eq 0) 'second run: no add commands issued'

# IPP
$f = New-FakeOs; $run = New-Run 'steps-ipp'
$r = Invoke-PiRecipeSteps -Steps $b1.Steps -BaseDir $run -RunRoot $run -Attempt 1
Check ($r.Status -eq 'Ok' -and @(Calls $f)[0] -eq 'AddIppPrinter Brother IPP ipp://10.0.0.50/ipp/print') 'AddIppPrinter issues the IPP command'
Check ((@(Get-PiCreated -RunRoot $run | ForEach-Object { $_.Kind }) -join ',') -eq 'PrinterDriver,Queue') 'IPP: the new class driver and the queue recorded (driver first, so undo removes the queue first)'
Check ((ConvertTo-PiIppHttpUrl 'ipp://10.0.0.50/ipp/print') -eq 'http://10.0.0.50:631/ipp/print' -and (ConvertTo-PiIppHttpUrl 'ipps://h:8000/x') -eq 'https://h:8000/x') 'ipp:// to http:// url conversion'

# shared connection
$f = New-FakeOs; $run = New-Run 'steps-conn'
$r = Invoke-PiRecipeSteps -Steps $b2.Steps -BaseDir $run -RunRoot $run -Attempt 2
Check (@(Calls $f) -join '|' -eq 'AddConnectionAsAdmin \\srv1\Brother|RemovePrinter \\srv1\Brother|PrintUiGa \\srv1\Brother|RestartSpooler') 'AddConnection: admin install, drop per-admin connection, printui /ga, restart spooler'
Check ((@(Get-PiCreated -RunRoot $run | ForEach-Object { $_.Kind }) -join ',') -eq 'PrinterDriver,Connection') 'AddConnection records the new driver and the connection'
$n = @(Calls $f).Count
[void](Invoke-PiRecipeSteps -Steps $b2.Steps -BaseDir $run -RunRoot $run -Attempt 2)
Check (@(Calls $f).Count -eq $n) 'AddConnection twice: second time does nothing'
$f = New-FakeOs; $run = New-Run 'steps-conn2'
[void]$f.Printers.Add([pscustomobject]@{ Name = '\\srv1\Brother'; DriverName = 'Server Driver'; PortName = 'x'; PrinterStatus = 'Normal' })
[void]$f.Drivers.Add('Server Driver')
[void](Invoke-PiRecipeSteps -Steps $b2.Steps -BaseDir $run -RunRoot $run -Attempt 2)
Check (@(Calls $f | Where-Object { $_ -like 'RemovePrinter*' }).Count -eq 0 -and @(Get-PiCreated -RunRoot $run | Where-Object { $_.Kind -eq 'PrinterDriver' }).Count -eq 0) 'a connection the admin already had is neither re-added nor removed'

# installer
$f = New-FakeOs; $run = New-Run 'steps-inst'
Put-File $run 'package\attempt-3\suite\full.exe' 'exe'
$r = Invoke-PiRecipeSteps -Steps $b3.Steps -BaseDir $run -RunRoot $run -Attempt 3
$sw = @(Get-PiCreated -RunRoot $run)
Check ($r.Status -eq 'Ok' -and $sw.Count -eq 1 -and $sw[0].Kind -eq 'Software' -and $sw[0].Detail.UninstallString -eq 'C:\vendor\unins.exe /s') 'RunInstaller records Software with the uninstall string found by diffing'
Check (@(Calls $f)[0] -like 'RunProcess full.exe |*interactive=True') 'RunInstaller with Interactive true runs visibly'

# USB
$f = New-FakeOs; $run = New-Run 'steps-usb'
Put-File $run 'package\attempt-5\net-inf\x64\BRPRI.INF' 'inf'
$b5b = New-PiInstallSteps -Plan $plan -Attempt 5 -Get (Fx 'get-all.json') -Device $devUsb -Pc $pc -QueueName 'Brother MFC-L2750DW (USB)'
$b5steps = @($b5b.Steps | Where-Object { $_.Kind -eq 'WaitUsbDevice' })
$f.Answers.Add('') | Out-Null
$r = Invoke-PiRecipeSteps -Steps $b5steps -BaseDir $run -RunRoot $run -Attempt 5
$cu = @(Calls $f)
Check ($r.Status -eq 'Ok' -and $cu[0] -eq "Ask Plug in the printer's USB cable and turn the printer on, then press Enter (S to stop): ") 'WaitUsbDevice asks the PlugInUsb prompt first'
Check ($cu -contains 'RenamePrinter Brother MFC-L2750DW series -> Brother MFC-L2750DW (USB)') 'USB: the Plug and Play queue is renamed to the planned name'
$q = @(Get-PiCreated -RunRoot $run)
Check ($q.Count -eq 1 -and $q[0].Kind -eq 'Queue' -and $q[0].Name -eq 'Brother MFC-L2750DW (USB)') 'USB: queue recorded under its final name'
$f = New-FakeOs; $run = New-Run 'steps-usb2'; $f.Answers.Add('S') | Out-Null
$r = Invoke-PiRecipeSteps -Steps $b5steps -BaseDir $run -RunRoot $run -Attempt 5
Check ($r.Status -eq 'NeedsInput') 'WaitUsbDevice: S -> NeedsInput'
$f = New-FakeOs; $run = New-Run 'steps-usb3'; $f.Usb.Add([pscustomobject]@{ Name = 'Brother MFC-L2750DW series'; InstanceId = 'U' }) | Out-Null
$f.UsbQueues.Add([pscustomobject]@{ Name = 'Brother MFC-L2750DW series'; DriverName = 'x'; PortName = 'USB001' }) | Out-Null
[void]$f.Printers.Add([pscustomobject]@{ Name = 'Brother MFC-L2750DW series'; DriverName = 'x'; PortName = 'USB001'; PrinterStatus = 'Normal' })
$r = Invoke-PiRecipeSteps -Steps @([pscustomobject]@{ Kind = 'WaitUsbDevice'; Vendor = 'brother'; Model = 'MFC-L2750DW'; TimeoutSec = 6; QueueName = 'Q'; DriverName = 'D' }) -BaseDir $run -RunRoot $run -Attempt 0
Check (@(Calls $f | Where-Object { $_ -like 'Ask*' }).Count -eq 0) 'WaitUsbDevice: printer already plugged in -> no prompt for the cable'

# Configure + UserDefault
$f = New-FakeOs; $run = New-Run 'steps-cfg'
[void]$f.Printers.Add([pscustomobject]@{ Name = 'Old'; DriverName = 'D'; PortName = 'P'; PrinterStatus = 'Normal' })
$cfgSteps = @([pscustomobject]@{ Kind = 'Configure'; Queue = 'Old'; PaperSize = 'A4'; Duplex = '' }, [pscustomobject]@{ Kind = 'UserDefault'; Queue = 'Old'; SetDefault = $true })
$r = Invoke-PiRecipeSteps -Steps $cfgSteps -BaseDir $run -RunRoot $run -Attempt 0
$cc = @(Calls $f)
Check ($cc[0] -eq 'SetPrintConfiguration Old paper=A4 duplex=' -and $cc[1] -eq 'RunUserTask PC1\Student') 'Configure sets A4 (duplex untouched); UserDefault runs a task as the signed-in user'
$st = @(Get-PiCreated -RunRoot $run)
Check ($st.Count -eq 1 -and $st[0].Kind -eq 'Setting' -and $st[0].Detail.Before.PaperSize -eq 'Letter') 'Configure on a pre-existing queue records Setting with Detail.Before'
$f = New-FakeOs; $run = New-Run 'steps-cfg2'
$f.UserTaskOk = $false
[void]$f.Printers.Add([pscustomobject]@{ Name = 'Old'; DriverName = 'D'; PortName = 'P'; PrinterStatus = 'Normal' })
$r = Invoke-PiRecipeSteps -Steps @($cfgSteps[1]) -BaseDir $run -RunRoot $run -Attempt 0
Check (@(Calls $f) -contains 'RegisterLogonTask PC1\Student' -and @(Get-PiCreated -RunRoot $run | Where-Object { $_.Kind -eq 'UserTask' }).Count -eq 1) 'UserDefault: task failed -> logon task registered and recorded as UserTask'
$f = New-FakeOs; $run = New-Run 'steps-cfg3'; $f.User = ''; $f.LastUser = 'PC1\Maya'
$r = Invoke-PiRecipeSteps -Steps @($cfgSteps[1]) -BaseDir $run -RunRoot $run -Attempt 0
Check (@(Calls $f) -contains 'RegisterLogonTask PC1\Maya' -and -not (@(Calls $f) -contains 'RunUserTask PC1\Maya')) 'UserDefault: nobody signed in -> logon task for the last user'
$f = New-FakeOs; $run = New-Run 'steps-cfg4'
$r = Invoke-PiRecipeSteps -Steps @([pscustomobject]@{ Kind = 'Configure'; Queue = '\\srv1\Brother'; PaperSize = 'A4'; Duplex = '' }) -BaseDir $run -RunRoot $run -Attempt 0
Check (@(Calls $f).Count -eq 0) 'Configure leaves a shared queue alone'
$scr = New-PiDefaultPrinterScript -Queue "O'Brien" -DeleteTask 'T1'
Check ($scr -like "*SetDefaultPrinter('O''Brien')*" -and $scr -like "*/delete /tn 'T1'*") 'default-printer script escapes quotes and can delete its own task'

# unknown kind / failure
$f = New-FakeOs; $run = New-Run 'steps-bad'
$r = Invoke-PiRecipeSteps -Steps @([pscustomobject]@{ Kind = 'Nope' }) -BaseDir $run -RunRoot $run -Attempt 0
Check ($r.Status -eq 'Failed' -and $r.Message -like '*Unknown step kind*') 'unknown step kind fails'

# dry run
$f = New-FakeOs; $run = New-Run 'steps-dry'
$r = Invoke-PiRecipeSteps -Steps $b0.Steps -BaseDir (New-Run 'dry-base') -RunRoot $run -Attempt 0 -DryRun 2>$null
Check ($r.Status -eq 'Failed') 'dry run still checks that the INF file exists'
Put-File $run 'package\attempt-0\net-inf\x64\BRPRI.INF' 'inf'; Put-File $run 'package\attempt-0\net-scan-inf\BRSCAN.INF' 'inf'
$r = Invoke-PiRecipeSteps -Steps $b0.Steps -BaseDir $run -RunRoot $run -Attempt 0 -DryRun
Check ($r.Status -eq 'Ok' -and @(Calls $f).Count -eq 0 -and -not (Test-Path (Join-Path $run 'created.json'))) 'dry run: no command issued, nothing recorded'
$threw = $false
try { Set-PiOsOverride -Overrides @{ NoSuchAction = { } } } catch { $threw = $true }
Check $threw 'overriding an unknown OS action is refused'

# ---------------------------------------------------------------------------------------------
Section 'existing queue handling'
$pcEx = Fx 'pc-existing.json'
$f = New-FakeOs; $run = New-Run 'exq1'; $f.Answers.Add('') | Out-Null
$d = Resolve-PiQueueDecision -RunRoot $run -Attempt 0 -Plan $plan -Device $devNet -Pc $pcEx
Check ($d.Decision -eq 'Keep' -and $d.QueueName -eq 'Brother MFC-L2750DW (10.0.0.50) (2)') 'empty answer = keep both; new queue gets " (2)"'
Check (@(Calls $f)[0] -eq 'Ask A printer for this device is already installed. Keep it and add the new one, or replace it? [K/r/s] ') 'ExistingQueue prompt text'
$n = @(Calls $f).Count
$d2 = Resolve-PiQueueDecision -RunRoot $run -Attempt 1 -Plan $plan -Device $devNet -Pc $pcEx
Check (@(Calls $f).Count -eq $n -and $d2.Decision -eq 'Keep') 'later attempts reuse the answer (no second question)'
$f = New-FakeOs; $run = New-Run 'exq2'; $f.Answers.Add('r') | Out-Null; $f.Answers.Add('REPLACE') | Out-Null
[void]$f.Printers.Add([pscustomobject]@{ Name = $qn; DriverName = 'Brother MFC-L2750DW series'; PortName = 'IP_10.0.0.50'; PrinterStatus = 'Normal' })
[void]$f.Drivers.Add('Brother MFC-L2750DW series'); [void]$f.Ports.Add('IP_10.0.0.50')
$d = Resolve-PiQueueDecision -RunRoot $run -Attempt 0 -Plan $plan -Device $devNet -Pc $pcEx
$cs = @(Get-PiCreated -RunRoot $run)
Check ($d.Decision -eq 'Replace' -and $d.QueueName -eq $qn -and @(Calls $f) -contains "RemovePrinter $qn") 'R + REPLACE removes the old queue'
Check ($cs.Count -eq 1 -and $cs[0].Kind -eq 'Setting' -and $cs[0].Detail.Action -eq 'ReplacedQueue' -and $cs[0].Detail.Before.PortName -eq 'IP_10.0.0.50') 'replace recorded as Setting with Detail.Before'
Check (@(Calls $f)[1] -eq 'Ask Type REPLACE to remove the existing printer and install the new one: ') 'ConfirmReplace prompt text'
$u = Invoke-PiUndo -RunRoot $run -Attempt 0
Check ($u.Removed -eq 1 -and @(Calls $f) -contains "AddPrinter $qn") 'undo of a replace recreates the old queue'
$f = New-FakeOs; $run = New-Run 'exq3'; $f.Answers.Add('R') | Out-Null; $f.Answers.Add('replace') | Out-Null
[void]$f.Printers.Add([pscustomobject]@{ Name = $qn; DriverName = 'D'; PortName = 'P'; PrinterStatus = 'Normal' })
$d = Resolve-PiQueueDecision -RunRoot $run -Attempt 0 -Plan $plan -Device $devNet -Pc $pcEx
Check ($d.Decision -eq 'Keep' -and @(Calls $f | Where-Object { $_ -like 'RemovePrinter*' }).Count -eq 0) 'anything but exactly REPLACE keeps both and removes nothing'
$f = New-FakeOs; $run = New-Run 'exq4'; $f.Answers.Add('s') | Out-Null
$d = Resolve-PiQueueDecision -RunRoot $run -Attempt 0 -Plan $plan -Device $devNet -Pc $pcEx
Check ($d.Status -eq 'NeedsInput') 'S -> NeedsInput'
$f = New-FakeOs; $run = New-Run 'exq5'
$d = Resolve-PiQueueDecision -RunRoot $run -Attempt 0 -Plan $plan -Device $devNet -Pc $pc
Check ($d.Decision -eq 'None' -and $d.QueueName -eq $qn -and @(Calls $f).Count -eq 0) 'no existing queue: no question'

# ---------------------------------------------------------------------------------------------
Section 'Undo: order, only what this run created'
$f = New-FakeOs; $run = New-Run 'undo1'
Put-File $run 'package\attempt-0\net-inf\x64\BRPRI.INF' 'inf'; Put-File $run 'package\attempt-0\net-scan-inf\BRSCAN.INF' 'inf'
[void]$f.Printers.Add([pscustomobject]@{ Name = 'Somebody elses queue'; DriverName = 'Other'; PortName = 'LPT1'; PrinterStatus = 'Normal' })
[void]$f.Drivers.Add('Other')
[void](Invoke-PiRecipeSteps -Steps $b0.Steps -BaseDir $run -RunRoot $run -Attempt 0)
[void](Invoke-PiRecipeSteps -Steps $b1.Steps -BaseDir $run -RunRoot $run -Attempt 1)
$f.Calls.Clear()
$u = Invoke-PiUndo -RunRoot $run -Attempt 0
$uc = @(Calls $f)
Check ($u.Removed -eq 5 -and $u.Failed -eq 0) 'undo attempt 0 removes its 5 items'
Check (($uc -join '|') -eq "RemovePrinter $qn|RemovePort IP_10.0.0.50|RemovePrinterDriver Brother MFC-L2750DW series|DeleteDriverStore oem100.inf|DeleteDriverStore oem99.inf") 'reverse order: queue, port, printer driver, then driver store'
Check ($f.Printers.Count -eq 2 -and ($f.Printers | Where-Object { $_.Name -eq 'Somebody elses queue' })) 'a queue this run did not create is untouched'
$left = @(Get-PiCreated -RunRoot $run | Where-Object { -not (Get-PiProp $_ 'Removed' $false) })
Check ($left.Count -eq 2 -and @($left | Where-Object { $_.Attempt -ne 1 }).Count -eq 0) 'only attempt 1 items are left unremoved'
Check (@(Get-PiCreated -RunRoot $run -Attempt 0 | Where-Object { Get-PiProp $_ 'Removed' $false }).Count -eq 5) 'removed items are marked Removed in created.json'
$u = Invoke-PiUndo -RunRoot $run -Attempt 0
Check ($u.Total -eq 0) 'undo twice: nothing left to do'
$f.Calls.Clear()
$u = Invoke-PiUndo -RunRoot $run
Check ($u.Removed -eq 2 -and @(Calls $f)[0] -eq 'RemovePrinter Brother IPP') 'whole-run undo removes the rest (the IPP queue and its driver)'
# in-use driver is kept
$f = New-FakeOs; $run = New-Run 'undo2'
Add-PiCreated -RunRoot $run -Attempt 0 -Kind PrinterDriver -Name 'Shared Drv'
[void]$f.Drivers.Add('Shared Drv'); [void]$f.Printers.Add([pscustomobject]@{ Name = 'Other queue'; DriverName = 'Shared Drv'; PortName = 'P'; PrinterStatus = 'Normal' })
$u = Invoke-PiUndo -RunRoot $run -Attempt 0
Check ($u.Kept -eq 1 -and $u.Removed -eq 0 -and $u.Failed -eq 0 -and @(Calls $f | Where-Object { $_ -like 'RemovePrinterDriver*' }).Count -eq 0) 'a driver still used by another queue is kept, not failed'
# software + connection + user task + setting
$f = New-FakeOs; $run = New-Run 'undo3'
Add-PiCreated -RunRoot $run -Attempt 0 -Kind Software -Name 'Suite' -Detail @{ UninstallString = 'C:\x\unins.exe /s' }
Add-PiCreated -RunRoot $run -Attempt 0 -Kind Connection -Name '\\srv1\Brother'
Add-PiCreated -RunRoot $run -Attempt 0 -Kind UserTask -Name 'RIT-T1'
Add-PiCreated -RunRoot $run -Attempt 0 -Kind Setting -Name 'cfg' -Detail @{ Action = 'PrintConfiguration'; Queue = 'Old'; Before = @{ PaperSize = 'Letter'; DuplexingMode = 'OneSided' } }
[void]$f.Printers.Add([pscustomobject]@{ Name = 'Old'; DriverName = 'D'; PortName = 'P'; PrinterStatus = 'Normal' })
[void]$f.Conn.Add('\\srv1\Brother')
$u = Invoke-PiUndo -RunRoot $run
Check (($u.Removed -eq 4) -and (@(Calls $f) -join '|') -eq 'SetPrintConfiguration Old paper=Letter duplex=OneSided|UnregisterTask RIT-T1|PrintUiGd \\srv1\Brother|RestartSpooler|RunUninstall C:\x\unins.exe /s') 'Setting restored, UserTask removed, connection /gd, software uninstalled (reverse order)'

# ---------------------------------------------------------------------------------------------
Section 'INF reading, signature and zip safety'
$info = Read-PiInfInfo -Path (Join-Path $fx 'sample.inf')
Check ($info.Class -eq 'Printer' -and @($info.Catalogs)[0] -eq 'BRPRI.cat') 'INF: class and catalog file (comment stripped)'
Check ((@($info.Models | ForEach-Object { $_.Name }) -contains 'Brother MFC-L2700DW series') -and ((@($info.Archs) -join ',') -eq 'x64,x86')) 'INF: models resolved through [Strings], architectures from decorations'
$sc = Get-PiInfMatchScore -Info $info -InfPath 'x.inf' -DriverName 'Brother MFC-L2750DW series' -InfHint '' -Arch 'x64'
Check ($sc.Score -eq 3 -and $sc.Model -eq 'Brother MFC-L2750DW series') 'INF: exact driver name scores 3'
$sc = Get-PiInfMatchScore -Info $info -InfPath 'x.inf' -DriverName 'Brother Other' -InfHint '' -Arch 'x64'
Check ($sc.Score -eq 0) 'INF: unrelated driver name scores 0'
$sc = Get-PiInfMatchScore -Info $info -InfPath 'x.inf' -DriverName 'Brother MFC-L2750DW series' -InfHint '' -Arch 'ARM64'
Check ($sc.Score -eq 0) 'INF: no ARM64 model -> no match on an ARM64 PC'
$pk = Join-Path $tmpRoot 'pkg'; New-Item -ItemType Directory -Path (Join-Path $pk 'x64') -Force | Out-Null
Copy-Item (Join-Path $fx 'sample.inf') (Join-Path $pk 'x64\BRPRI.INF')
$found = @(Find-PiPackageInfs -Root $pk -Class Printer -DriverName 'Brother MFC-L2750DW series' -Arch 'x64')
Check ($found.Count -eq 1 -and $found[0].Score -eq 3) 'package search finds the printer INF'
Check (@(Find-PiPackageInfs -Root $pk -Class Image -DriverName 'Brother MFC-L2750DW series' -Arch 'x64').Count -eq 0) 'a printer INF is not offered as a scanner INF'
$cs = Test-PiCatalogSignature -InfPath $found[0].Path -Catalogs $found[0].Catalogs -Vendor 'brother' -Root $pk
Check (-not $cs.Ok -and $cs.Reason -like '*missing*') 'INF whose catalog is missing is refused'
[IO.File]::WriteAllText((Join-Path $pk 'x64\BRPRI.cat'), 'not a real catalog')
$cs = Test-PiCatalogSignature -InfPath $found[0].Path -Catalogs $found[0].Catalogs -Vendor 'brother' -Root $pk
Check (-not $cs.Ok) 'INF with an unsigned catalog is refused'
$cs = Test-PiCatalogSignature -InfPath $found[0].Path -Catalogs @() -Vendor 'brother'
Check (-not $cs.Ok -and $cs.Reason -like '*no catalog*') 'INF without a CatalogFile is refused'
Add-Type -AssemblyName System.IO.Compression; Add-Type -AssemblyName System.IO.Compression.FileSystem
$evil = Join-Path $tmpRoot 'evil.zip'
$zs = [IO.File]::Open($evil, 'Create'); $za = New-Object IO.Compression.ZipArchive($zs, [IO.Compression.ZipArchiveMode]::Create)
$en = $za.CreateEntry('..\escape.txt'); $w = New-Object IO.StreamWriter($en.Open()); $w.Write('x'); $w.Close(); $za.Dispose(); $zs.Close()
$threw = $false; try { [void](Expand-PiZipSafe -Zip $evil -Dest (Join-Path $tmpRoot 'zipdest')) } catch { $threw = $true }
Check ($threw -and -not (Test-Path (Join-Path $tmpRoot 'escape.txt'))) 'zip with a path outside the folder is refused (zip-slip)'

# ---------------------------------------------------------------------------------------------
Section '8-Test helpers'
$f = New-FakeOs
$f.Jobs = @([pscustomobject]@{ Id = 1; JobStatus = 'Printing' }, [pscustomobject]@{ Id = 1; JobStatus = 'Printing' })
$w = Wait-PiTestPageJob -Queue 'Q'
Check ($w.Result -eq 'Printed') 'test page: job seen, then gone with a healthy queue = Printed'
$f = New-FakeOs; $f.Jobs = @(1..10 | ForEach-Object { [pscustomobject]@{ Id = 1; JobStatus = 'Error, Offline' } })
$w = Wait-PiTestPageJob -Queue 'Q'
Check ($w.Result -eq 'Failed' -and $w.Detail -like '*stuck*') 'test page: job stuck in Error = Failed'
$f = New-FakeOs; $f.Status = 'Offline'
$w = Wait-PiTestPageJob -Queue 'Q'
Check ($w.Result -eq 'Failed') 'test page: queue offline = Failed'
$f = New-FakeOs
$w = Wait-PiTestPageJob -Queue 'Q' -SeeJobSeconds 4
Check ($w.Result -eq 'Printed' -and $w.Detail -like '*never seen*') 'test page: job never seen but queue healthy = Printed with a note'
$f = New-FakeOs; $f.Scanners = @('Brother MFC-L2750DW', 'Other')
Check ((Test-PiScannerListed -Vendor 'brother' -Model 'MFC-L2750DW') -and -not (Test-PiScannerListed -Vendor 'epson' -Model 'XP-5100')) 'scanner matched by model name in the WIA / Image device list'

# ---------------------------------------------------------------------------------------------
Section 'recipe (9-Report)'
$run = New-Run 'recipe1'
Put-File $run 'package\attempt-0\net-inf\x64\BRPRI.INF' 'inf'; Put-File $run 'package\attempt-0\net-inf\x64\BRPRI.cat' 'cat'
Put-File $run 'package\attempt-0\net-inf\x64\BRPRI.dll' 'dll'; Put-File $run 'package\attempt-0\net-scan-inf\BRSCAN.INF' 'scaninf'
Put-File $run 'package\attempt-0\unused\junk.bin' 'junk'
$stepsDoc = [pscustomobject]@{ SchemaVersion = 1; Attempt = 0; Requirements = $b0.Requirements; Steps = @($b0.Steps) + @([pscustomobject]@{ Kind = 'Configure'; Queue = $qn; PaperSize = 'A4'; Duplex = '' }, [pscustomobject]@{ Kind = 'UserDefault'; Queue = $qn; SetDefault = $true }) }
Write-PiJson -Path (Join-Path $run 'steps-attempt-0.json') -Object $stepsDoc
$rec = New-PiRecipe -RunRoot $run -Attempt 0 -Plan $plan -Device $devNet -Pc $pc -QueueName $qn
$rd = Join-Path $run 'recipe'
$rj = Read-PiJson -Path (Join-Path $rd 'recipe.json')
Check ($null -ne $rj -and $rj.SchemaVersion -eq 1 -and $rj.Printer.Model -eq 'MFC-L2750DW') 'recipe.json written'
Check ((Test-Path (Join-Path $rd 'package\net-inf\x64\BRPRI.INF')) -and (Test-Path (Join-Path $rd 'package\net-inf\x64\BRPRI.cat')) -and (Test-Path (Join-Path $rd 'package\net-scan-inf\BRSCAN.INF'))) 'recipe holds the referenced files (and their folder mates) without the attempt-<n> level'
Check (-not (Test-Path (Join-Path $rd 'package\unused'))) 'recipe does not copy files no step referenced'
$si = @($rj.Steps | Where-Object { $_.Kind -eq 'StageInf' })
Check ($si[0].Inf -eq 'package\net-inf\x64\BRPRI.INF') 'step paths rewritten relative to the recipe folder'
$pf = @($rj.PackageFiles)
Check ($pf.Count -eq 4 -and @($pf | Where-Object { $_.Sha256.Length -ne 64 }).Count -eq 0) 'every package file has a sha256'
Check ($rec.Pushable -eq $true -and $rj.Pushable -eq $true) 'network + silent = pushable'
$fit = Test-PiRecipeFits -RecipeDir $rd -Recipe $rj -Architecture 'x64' -ProtectedPrintMode $false -SkipReachable
Check ($fit.Fits) 'recipe fits an x64 PC without protected print mode'
$fit = Test-PiRecipeFits -RecipeDir $rd -Recipe $rj -Architecture 'ARM64' -ProtectedPrintMode $false -SkipReachable
Check (-not $fit.Fits -and ($fit.Problems -join ' ') -like '*ARM64*') 'recipe does not fit ARM64'
$fit = Test-PiRecipeFits -RecipeDir $rd -Recipe $rj -Architecture 'x64' -ProtectedPrintMode $true -SkipReachable
Check (-not $fit.Fits -and ($fit.Problems -join ' ') -like '*protected print mode*') 'driver recipe does not fit a PC in protected print mode'
[IO.File]::WriteAllText((Join-Path $rd 'package\net-inf\x64\BRPRI.dll'), 'tampered')
$fit = Test-PiRecipeFits -RecipeDir $rd -Recipe $rj -Architecture 'x64' -ProtectedPrintMode $false -SkipReachable
Check (-not $fit.Fits -and ($fit.Problems -join ' ') -like '*changed*') 'a changed package file is detected by sha256'

$run = New-Run 'recipe2'
Put-File $run 'package\attempt-0\net-inf\x64\BRPRI.INF' 'inf'
Write-PiJson -Path (Join-Path $run 'steps-attempt-5.json') -Object ([pscustomobject]@{ SchemaVersion = 1; Requirements = $b5.Requirements; Steps = @($b5.Steps) })
$rec = New-PiRecipe -RunRoot $run -Attempt 5 -Plan $plan -Device $devUsb -Pc $pc -QueueName 'Q'
Check ($rec.Pushable -eq $false -and $rec.PushNotes -like '*USB*') 'USB recipe: not pushable, notes say why'
$run = New-Run 'recipe3'
Put-File $run 'package\attempt-3\suite\full.exe' 'exe'
Write-PiJson -Path (Join-Path $run 'steps-attempt-3.json') -Object ([pscustomobject]@{ SchemaVersion = 1; Requirements = $b3.Requirements; Steps = @($b3.Steps) })
$rec = New-PiRecipe -RunRoot $run -Attempt 3 -Plan $plan -Device $devNet -Pc $pc -QueueName ''
Check ($rec.Pushable -eq $false -and $rec.PushNotes -like '*own window*') 'interactive installer recipe: not pushable, notes say why'
$run = New-Run 'recipe4'
Write-PiJson -Path (Join-Path $run 'steps-attempt-1.json') -Object ([pscustomobject]@{ SchemaVersion = 1; Requirements = $b1.Requirements; Steps = @($b1.Steps) })
$rec = New-PiRecipe -RunRoot $run -Attempt 1 -Plan $plan -Device $devNet -Pc $pc -QueueName $qn
Check ($rec.Pushable -eq $true -and (Test-Path (Join-Path $run 'recipe\recipe.json')) -and $rec.Recipe.Requirements.IppOnly) 'IPP recipe: pushable, IppOnly, no package files'

# 9-Report as a script against a fixture run (no OS calls: the queue comes from test-attempt json)
$run = New-Run 'report1'
Copy-Item (Join-Path $fx 'plan-all.json') (Join-Path $run 'plan.json'); Copy-Item (Join-Path $fx 'device-network.json') (Join-Path $run 'device.json'); Copy-Item (Join-Path $fx 'pc.json') (Join-Path $run 'pc.json')
Put-File $run 'package\attempt-0\net-inf\x64\BRPRI.INF' 'inf'; Put-File $run 'package\attempt-0\net-scan-inf\BRSCAN.INF' 'inf'
Write-PiJson -Path (Join-Path $run 'steps-attempt-0.json') -Object $stepsDoc
Write-PiJson -Path (Join-Path $run 'state.json') -Object ([pscustomobject]@{ SchemaVersion = 1; CurrentAttempt = 0; Succeeded = 0; Attempts = @([pscustomobject]@{ Index = 0; Outcome = 'Ok'; FailedStage = ''; Message = '' }) })
Write-PiJson -Path (Join-Path $run 'test-attempt-0.json') -Object ([pscustomobject]@{ SchemaVersion = 1; Attempt = 0; Ok = $true; Queue = $qn; TestPage = 'Printed'; ScannerListed = $true; Checks = @([pscustomobject]@{ Name = 'Test page'; Ok = $true; Detail = 'fine' }); Warnings = @() })
Add-PiCreated -RunRoot $run -Attempt 0 -Kind Queue -Name $qn
function Invoke-Child {
    param([string]$Script, [string[]]$ScriptArgs, [string]$StdIn = '', [int]$TimeoutSec = 180)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $a = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $Script
    foreach ($x in $ScriptArgs) { if ($x.StartsWith('-')) { $a += ' ' + $x } else { $a += ' "' + $x + '"' } }
    $psi.Arguments = $a; $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if ($StdIn) { $p.StandardInput.Write($StdIn) }
    $p.StandardInput.Close()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill() } catch { }; return @{ Code = -99; Out = 'TIMEOUT'; Err = '' } }
    $p.WaitForExit()
    return @{ Code = $p.ExitCode; Out = $o.Result; Err = $e.Result }
}
$ch = Invoke-Child (Join-Path $eng '9-Report.ps1') @('-RunRoot', $run)
Check ($ch.Code -eq 0) ('9-Report exits 0 (' + $ch.Code + ')')
$result = Read-PiJson -Path (Join-Path $run 'result.json')
Check ($null -ne $result -and $result.Ok -eq $true -and $result.Queue -eq $qn -and $result.PrintMethod -eq 'VendorDriverOnly' -and $result.TestPage -eq 'Printed' -and $result.Pushable -eq $true) 'result.json has the contract shape and values'
Check (@($result.Reminders) -contains 'Reserve 10.0.0.50 in the router (DHCP reservation), so the printer keeps its address.') 'reminder: reserve the IP in the router'
$rep = [IO.File]::ReadAllText((Join-Path $run 'report.txt')); $job = [IO.File]::ReadAllText((Join-Path $run 'jobcard.txt'))
Check ($rep -like '*Undo.ps1*-RunRoot*' -and $rep -like '*Printer name in Windows: Brother*' -and $rep -like "*Prints with: the manufacturer's driver for this model*") 'report.txt names the queue, the way it was installed (in words) and the undo command'
Check ($job -like '*PC1*' -and $job -like "*Installed with: the manufacturer's driver for this model*" -and $job -notmatch '(?i)password' -and @($job -split "`r?`n" | Where-Object { $_ }).Count -le 7) 'jobcard.txt is short and holds PC, printer, way, queue, result'
Check ($rep -cnotmatch 'VendorDriverOnly|VendorScanDriver|net-inf|net-scan-inf|PrinterDriver|DriverStore|oem\d+\.inf' -and $job -cnotmatch 'VendorDriverOnly|net-inf|Method:') 'report.txt and jobcard.txt hold no method names, option ids or item kinds'
Check (Test-Path (Join-Path $run 'recipe\recipe.json')) '9-Report writes the recipe'

# ---------------------------------------------------------------------------------------------
Section '5-Get: allowed domain and signature rejection'
$run = New-Run 'get1'
Copy-Item (Join-Path $fx 'plan-all.json') (Join-Path $run 'plan.json'); Copy-Item (Join-Path $fx 'pc.json') (Join-Path $run 'pc.json')
$p2 = Read-PiJson -Path (Join-Path $run 'plan.json')
$p2.Options[5].Package.Url = 'https://evil.example.com/full.exe'
Add-Member -InputObject $p2.Options[5].Package -NotePropertyName SupportUrl -NotePropertyValue '' -Force
Write-PiJson -Path (Join-Path $run 'plan.json') -Object $p2
$ch = Invoke-Child (Join-Path $eng '5-Get.ps1') @('-RunRoot', $run, '-Attempt', '3') "S`r`n"
Check ($ch.Code -eq 4) ('URL outside the allowed domains is not downloaded; hand-off prompt, S -> NeedsInput (exit ' + $ch.Code + ')')
Check ($ch.Out -like '*not one this tool trusts*' -and $ch.Out -like '*has to be downloaded by hand*' -and $ch.Out.Contains('Put the downloaded file in the folder shown above, then press Enter (S to stop): ')) 'untrusted-address note, plain hand-off text and the exact ManualDownload prompt were printed'
Check ($ch.Out -match '(?m)^  Save the file in: \S.*package\\attempt-3\\' -and $ch.Out -notmatch '(?m)^  Download page: ') 'hand-off prints "  Save the file in: <folder>" and no Download page line when there is no address'
Check ($ch.Out -cnotmatch 'attempt 3|universal-exe|Handoff|VendorUniversal|Vendor page' ) 'hand-off text has no option id, enum value or attempt counter'
Check (@(Get-ChildItem -LiteralPath (Join-Path $run 'package') -Recurse -File -ErrorAction SilentlyContinue).Count -eq 0) 'nothing was downloaded from the blocked address'
# hand-off helper: exact link lines, page opened through explorer.exe (command layer), never Start-Process on the URL
$script:Opened = @()
Clear-PiOsOverride
Set-PiOsOverride -Overrides @{ OpenUrl = { param($a) $script:Opened += [string]$a.Url; return $true } }
$pageUrl = 'https://support.brother.com/g/b/productsearch.aspx?c=us&lang=en&q=QL-700'
$o1 = @(Show-PiManualDownload -Vendor 'brother' -Model 'QL-700' -SupportUrl $pageUrl -Folder 'C:\x\package\attempt-0\opt' *>&1)
$l1 = @($o1 | ForEach-Object { if ($_ -is [Management.Automation.InformationRecord]) { [string]$_.MessageData.Message } else { [string]$_ } })
Check ($l1 -contains ('  Download page: ' + $pageUrl) -and $l1 -contains '  Save the file in: C:\x\package\attempt-0\opt') 'hand-off prints the exact "  Download page: <url>" and "  Save the file in: <folder>" lines'
Check ($script:Opened.Count -eq 1 -and $script:Opened[0] -eq $pageUrl -and ($l1 -contains 'The page was opened in your browser.')) 'the page is opened once through the command layer (OpenUrl)'
Check (($l1 -join ' ') -like "*Brother's driver has to be downloaded by hand*" -and ($l1 -join ' ') -like '*Download the driver for the QL-700 from the page*') 'hand-off text is plain and names the model'
$script:Opened = @()
$o2 = @(Show-PiManualDownload -Vendor 'brother' -Model 'QL-700' -SupportUrl 'http://insecure.example.com/x' -Folder 'C:\x' *>&1)
$l2 = @($o2 | ForEach-Object { if ($_ -is [Management.Automation.InformationRecord]) { [string]$_.MessageData.Message } else { [string]$_ } })
Check ($script:Opened.Count -eq 0 -and @($l2 | Where-Object { $_ -like '  Download page:*' }).Count -eq 0) 'a non-https address is neither shown as a link nor opened'
Set-PiOsOverride -Overrides @{ OpenUrl = { param($a) return $false } }
$o3 = @(Show-PiManualDownload -Vendor 'hp' -Model '' -SupportUrl $pageUrl -Folder 'C:\x' *>&1)
$l3 = @($o3 | ForEach-Object { if ($_ -is [Management.Automation.InformationRecord]) { [string]$_.MessageData.Message } else { [string]$_ } })
Check ($l3 -contains 'Open the page from the link above.') 'when the page could not be opened the technician is told to use the link'
Clear-PiOsOverride
$recSrc = [IO.File]::ReadAllText((Join-Path $eng 'Recipe.psm1'))
Check ($recSrc -match 'Start-Process -FilePath ''explorer\.exe'' -ArgumentList \(''"'' \+ \$u \+ ''"''\)') 'the real OpenUrl hands the address to explorer.exe'
$direct = @()
foreach ($ff in @(Get-ChildItem -LiteralPath $eng -File | Where-Object { $_.Extension -in '.ps1', '.psm1' })) {
    foreach ($ln in @([IO.File]::ReadAllLines($ff.FullName) | Where-Object { $_ -match '^\s*[^#]*Start-Process\s+(-FilePath\s+)?\$(support|url|u|SupportUrl|page)\b' })) { $direct += ($ff.Name + ': ' + $ln.Trim()) }
}
Check ($direct.Count -eq 0) ('no script starts a web address directly with Start-Process (elevated) ' + ($direct -join ' | '))
$fake = Join-Path $tmpRoot 'fake-setup.exe'; [IO.File]::WriteAllText($fake, 'MZ this is not a signed program')
$ch = Invoke-Child (Join-Path $eng '5-Get.ps1') @('-RunRoot', $run, '-Attempt', '3', '-PackagePath', $fake)
$g = Read-PiJson -Path (Join-Path $run 'get-attempt-3.json')
Check ($ch.Code -eq 1 -and $null -ne $g -and $g.Ok -eq $false -and $g.Reason -like '*signature*') 'an unsigned installer fails the attempt (exit 1, get-attempt-3.json Ok false)'
$ch = Invoke-Child (Join-Path $eng '5-Get.ps1') @('-RunRoot', $run, '-Attempt', '0', '-PackagePath', (Join-Path $tmpRoot 'does-not-exist'))
Check ($ch.Code -eq 2) '-PackagePath that does not exist -> BadInput'
# zip with an unsigned INF package
$zipSrc = Join-Path $tmpRoot 'zipsrc'; New-Item -ItemType Directory -Path (Join-Path $zipSrc 'x64') -Force | Out-Null
Copy-Item (Join-Path $fx 'sample.inf') (Join-Path $zipSrc 'x64\BRPRI.INF'); [IO.File]::WriteAllText((Join-Path $zipSrc 'x64\BRPRI.cat'), 'unsigned')
$zipFile = Join-Path $tmpRoot 'driver.zip'; [IO.Compression.ZipFile]::CreateFromDirectory($zipSrc, $zipFile)
$run = New-Run 'get2'
Copy-Item (Join-Path $fx 'plan-all.json') (Join-Path $run 'plan.json'); Copy-Item (Join-Path $fx 'pc.json') (Join-Path $run 'pc.json')
$ch = Invoke-Child (Join-Path $eng '5-Get.ps1') @('-RunRoot', $run, '-Attempt', '5', '-PackagePath', $zipFile)
$g = Read-PiJson -Path (Join-Path $run 'get-attempt-5.json')
Check ($ch.Code -eq 1 -and $g.Ok -eq $false -and $g.Options[0].Reason -like '*catalog*' -and $g.Options[0].Infs[0].SignatureOk -eq $false) 'zip with an unsigned catalog: INF found, signature refused, attempt fails'

# ---------------------------------------------------------------------------------------------
Section 'Install-WithFallback attempt loop (stub stages)'
$stubRoot = Join-Path $tmpRoot 'stubtool'
New-Item -ItemType Directory -Path (Join-Path $stubRoot 'engine') -Force | Out-Null
Copy-Item -Path (Join-Path $eng '*') -Destination (Join-Path $stubRoot 'engine') -Recurse -Force
Copy-Item (Join-Path $tool 'policy.json') $stubRoot; Copy-Item (Join-Path $tool 'VERSION') $stubRoot -ErrorAction SilentlyContinue
$stubEng = Join-Path $stubRoot 'engine'
$stubText = @'
param([string]$RunRoot, [int]$Attempt = -1, [string]$PackagePath = '', [switch]$NoTestPage)
$name = '@@NAME@@'
$cfgPath = Join-Path $PSScriptRoot 'stubcfg.json'
$cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
Add-Content -LiteralPath (Join-Path $PSScriptRoot 'calls.log') -Value ('{0} {1} pkg={2}' -f $name, $Attempt, $PackagePath)
$key = '{0}:{1}' -f $name, $Attempt
$code = 0
if ($cfg.PSObject.Properties[$key]) { $code = [int]$cfg.$key }
exit $code
'@
foreach ($n in @('5-Get', '6-Install', '7-Configure', '8-Test', 'Undo')) {
    [IO.File]::WriteAllText((Join-Path $stubEng ($n + '.ps1')), $stubText.Replace('@@NAME@@', $n))
}
function Run-Loop {
    param([hashtable]$Config, [string]$StdIn = "y`r`n", [string]$Name, [string]$Pkg = '', [scriptblock]$Mutate = $null)
    $r = New-Run $Name
    Copy-Item (Join-Path $fx 'plan-all.json') (Join-Path $r 'plan.json')
    if ($null -ne $Mutate) { $pm = Read-PiJson -Path (Join-Path $r 'plan.json'); & $Mutate $pm; Write-PiJson -Path (Join-Path $r 'plan.json') -Object $pm }
    Write-PiJson -Path (Join-Path $stubEng 'stubcfg.json') -Object ([pscustomobject]$Config)
    $log = Join-Path $stubEng 'calls.log'; if (Test-Path $log) { Remove-Item $log }
    $a = @('-RunRoot', $r); if ($Pkg) { $a += @('-PackagePath', $Pkg) }
    $res = Invoke-Child (Join-Path $stubEng 'Install-WithFallback.ps1') $a $StdIn
    $calls = @(); if (Test-Path $log) { $calls = @(Get-Content $log) }
    return @{ Code = $res.Code; Out = $res.Out; Calls = $calls; Run = $r; State = (Read-PiJson -Path (Join-Path $r 'state.json')) }
}
$x = Run-Loop @{ 'x' = 0 } -Name 'loop-ok'
Check ($x.Code -eq 0 -and ($x.Calls -join '|') -eq '5-Get 0 pkg=|6-Install 0 pkg=|7-Configure 0 pkg=|8-Test 0 pkg=') 'all stages ok on attempt 0: Ok, no undo'
Check ($x.State.Succeeded -eq 0 -and $x.State.Attempts[0].Outcome -eq 'Ok') 'state.json records the success'
Check ($x.Out.Contains('Install the printer as planned? [y/N] ') -and $x.Out -like '*If that fails, try next:*' -and $x.Out -like "*Why: Brother's own driver*" -and $x.Out -like '*The plan for Brother MFC-L2750DW on the network at 10.0.0.50:*' -and $x.Out -like "*Print with: the manufacturer's driver for this model*") 'plan summary shows the printer, reason and fallbacks in words, then ApprovePlan'
Check ($x.Out -like '*Try 1 of 4: *' -and $x.Out -like '*The printer is installed and working.*') 'tries are counted from 1 and the success is said in words'
Check ($x.Out -cnotmatch 'net-inf|net-scan-inf|driverless-scan|universal-exe|attempt \d|VendorDriverOnly|VendorUniversal|VendorScanDriver|DriverlessScan|SharedQueue|VendorSuite|Handoff|Catalog|Builtin|\b(Network|Usb|Shared)\b|ExistingQueue|ManualDownload') 'plan summary and try lines hold no option id, Method/Source/Kind/Connection value or "attempt 0"'
$x = Run-Loop @{ '8-Test:0' = 7 } -Name 'loop-fb'
Check ($x.Out -like '*The printer did not pass its test.*' -and $x.Out -like '*Removing what this try installed, then trying the next way: *' -and $x.Out -like '*Try 2 of 4: *' -and $x.Out -cnotmatch 'attempt \d|8-Test|exit \d') 'a failed try says what failed in words, that it is being removed, and what comes next'
$h = Run-Loop @{ 'x' = 0 } -Name 'loop-handoff' -Mutate {
    param($p)
    $p.Printer.Connection = 'Usb'; $p.Printer.Address = ''; $p.Printer.Model = 'QL-700'; $p.QueueName = 'Brother QL-700'
    foreach ($o in $p.Options) { if ($o.Id -eq 'net-inf') { $o.Source = 'Handoff'; $o.Package.SupportUrl = 'https://support.brother.com/g/b/productsearch.aspx?c=us&lang=en&q=QL-700' } }
}
Check ($h.Out -like '*The plan for Brother QL-700 on USB:*' -and $h.Out -like '*Printer name in Windows: Brother QL-700*' -and $h.Out -like "*(you download it from their website)*") 'USB plan with a hand-off option: printer and way described in words'
Check ($h.Out -match '(?m)^  Download page: https://support\.brother\.com/g/b/productsearch\.aspx\?c=us&lang=en&q=QL-700\s*$') 'plan summary prints "  Download page: <https url>" for a hand-off option (once)'
Check (@([regex]::Matches($h.Out, '(?m)^  Download page: ')).Count -eq 1) 'the download page line is printed once, not once per use'
Check ($h.Out -cnotmatch 'brother-handoff|net-inf|attempt \d|Handoff|VendorDriverOnly|\bUsb\b') 'hand-off plan text has no option id, Method/Source value or attempt counter'
$x = Run-Loop @{ '8-Test:0' = 7 } -Name 'loop-fb2'
Check ($x.Code -eq 0 -and ($x.Calls -join '|') -eq '5-Get 0 pkg=|6-Install 0 pkg=|7-Configure 0 pkg=|8-Test 0 pkg=|Undo 0 pkg=|5-Get 1 pkg=|6-Install 1 pkg=|7-Configure 1 pkg=|8-Test 1 pkg=') 'TestFailed on attempt 0: undo attempt 0 only, then attempt 1 runs'
Check ($x.State.Succeeded -eq 1 -and $x.State.Attempts[0].Outcome -eq 'Undone' -and $x.State.Attempts[0].FailedStage -eq '8-Test' -and $x.State.Attempts[1].Outcome -eq 'Ok') 'state.json: attempt 0 Undone (8-Test), attempt 1 Ok'
$x = Run-Loop @{ '5-Get:0' = 1 } -Name 'loop-get'
Check ($x.Code -eq 0 -and $x.Calls[1] -eq 'Undo 0 pkg=' -and $x.Calls[2] -eq '5-Get 1 pkg=') 'a failed 5-Get is undone and the next attempt starts'
$cfgAll = @{}; foreach ($i in 0..5) { $cfgAll["8-Test:$i"] = 7 }
$x = Run-Loop $cfgAll -Name 'loop-allfail'
Check ($x.Code -eq 5) 'all attempts failed -> AllFailed (5)'
Check (@($x.Calls | Where-Object { $_ -like 'Undo *' }).Count -eq 4 -and @($x.Calls | Where-Object { $_ -like '5-Get *' }).Count -eq 4) 'MaxAttempts (4) honoured; every attempt undone'
$x = Run-Loop @{ '6-Install:0' = 4 } -Name 'loop-needs'
Check ($x.Code -eq 4 -and ($x.Calls -join '|') -eq '5-Get 0 pkg=|6-Install 0 pkg=|Undo 0 pkg=') 'NeedsInput from a stage: attempt undone, stop with the same code'
$x = Run-Loop @{ '6-Install:0' = 3 } -Name 'loop-decl'
Check ($x.Code -eq 3 -and ($x.Calls -join '|') -eq '5-Get 0 pkg=|6-Install 0 pkg=|Undo 0 pkg=') 'Declined from a stage: attempt undone, stop with Declined'
$x = Run-Loop @{ 'x' = 0 } -StdIn "n`r`n" -Name 'loop-no'
Check ($x.Code -eq 3 -and $x.Calls.Count -eq 0) 'ApprovePlan answered n: Declined, no stage ran'
$x = Run-Loop @{ 'x' = 0 } -StdIn "`r`n" -Name 'loop-empty'
Check ($x.Code -eq 3 -and $x.Calls.Count -eq 0) 'ApprovePlan with an empty answer = N (default)'
$x = Run-Loop @{ 'x' = 0 } -Name 'loop-pkg' -Pkg 'C:\some\driver.zip'
Check ($x.Calls[0] -eq '5-Get 0 pkg=C:\some\driver.zip') '-PackagePath is passed to 5-Get'

# ---------------------------------------------------------------------------------------------
Section 'Apply-Recipe check'
$arch = Get-PiArchitectureName
$other = 'ARM64'; if ($arch -eq 'ARM64') { $other = 'x64' }
$rdir = Join-Path $tmpRoot 'recipe-apply'; New-Item -ItemType Directory -Path (Join-Path $rdir 'package\a') -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $rdir 'package\a\x.inf'), 'inf')
$sha = Get-PiFileSha256 (Join-Path $rdir 'package\a\x.inf')
function Write-Recipe { param([string[]]$Archs, [bool]$Ipp, [string]$Sha)
    Write-PiJson -Path (Join-Path $rdir 'recipe.json') -Object ([pscustomobject]@{ SchemaVersion = 1; CreatedOn = 'PC1'; Printer = [pscustomobject]@{ Vendor = 'brother'; Model = 'X' }
            Requirements = [pscustomobject]@{ Architecture = @($Archs); ProtectedPrintMode = $false; IppOnly = $Ipp; NeedsReachable = ''; Interactive = $false }
            Steps = @(); PackageFiles = @([pscustomobject]@{ Path = 'package\a\x.inf'; Sha256 = $Sha }) }) }
Write-Recipe @($arch) $true $sha
$ch = Invoke-Child (Join-Path $eng 'Apply-Recipe.ps1') @('-RecipeDir', $rdir, '-CheckOnly', '-LogDir', (Join-Path $tmpRoot 'applylogs'))
Check ($ch.Code -eq 0) ('matching recipe, -CheckOnly -> Ok (' + $ch.Code + ')')
Write-Recipe @($other) $true $sha
$ch = Invoke-Child (Join-Path $eng 'Apply-Recipe.ps1') @('-RecipeDir', $rdir, '-CheckOnly', '-LogDir', (Join-Path $tmpRoot 'applylogs'))
Check ($ch.Code -eq 6 -and $ch.Out -like "*$other*") 'wrong architecture -> DoesNotFit (6) and the reason is printed'
Write-Recipe @($arch) $true ('0' * 64)
$ch = Invoke-Child (Join-Path $eng 'Apply-Recipe.ps1') @('-RecipeDir', $rdir, '-CheckOnly', '-LogDir', (Join-Path $tmpRoot 'applylogs'))
Check ($ch.Code -eq 6 -and $ch.Out -like '*changed since it was recorded*') 'package sha256 mismatch -> DoesNotFit'
$ch = Invoke-Child (Join-Path $eng 'Apply-Recipe.ps1') @('-RecipeDir', (Join-Path $tmpRoot 'nope'), '-CheckOnly')
Check ($ch.Code -eq 2) 'missing recipe folder -> BadInput'

# ---------------------------------------------------------------------------------------------
Section 'prompt texts equal CONTRACTS.md'
$contracts = [IO.File]::ReadAllText((Join-Path $tool 'CONTRACTS.md'))
$all = ''
foreach ($ff in @(Get-ChildItem -LiteralPath $eng -File | Where-Object { $_.Extension -in '.ps1', '.psm1' })) { $all += [IO.File]::ReadAllText($ff.FullName) + "`n" }
$mine = @{ ApprovePlan = 'Install-WithFallback.ps1'; ExistingQueue = 'Install.Helpers.psm1'; ConfirmReplace = 'Install.Helpers.psm1'; PlugInUsb = 'Recipe.psm1'
    ManualDownload = '5-Get.ps1'; ConfirmUndo = 'Undo.ps1'; ApplyRecipe = 'Apply-Recipe.ps1' }
foreach ($id in $mine.Keys) {
    $m = [regex]::Match($contracts, '(?m)^\|\s*' + $id + '\s*\|[^|]*\|\s*`([^`]*)`')
    $src = [IO.File]::ReadAllText((Join-Path $eng $mine[$id]))
    Check ($m.Success -and ($src.Contains("'" + $m.Groups[1].Value + "'") -or $src.Contains('"' + $m.Groups[1].Value + '"'))) ("prompt $id matches CONTRACTS.md byte for byte in $($mine[$id])")
}

# ---------------------------------------------------------------------------------------------
Section 'house rules'
$bad = @()
foreach ($ff in @(Get-ChildItem -LiteralPath $eng -File | Where-Object { $_.Name -in @('Recipe.psm1', 'Install.Helpers.psm1', 'Install-WithFallback.ps1', '5-Get.ps1', '6-Install.ps1', '7-Configure.ps1', '8-Test.ps1', '9-Report.ps1', 'Undo.ps1', 'Apply-Recipe.ps1') })) {
    $bytes = [IO.File]::ReadAllBytes($ff.FullName)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) { $bad += ($ff.Name + ' BOM') }
    if (@($bytes | Where-Object { $_ -gt 127 }).Count -gt 0) { $bad += ($ff.Name + ' non-ASCII') }
    $t = [IO.File]::ReadAllText($ff.FullName)
    if ($t -match '(?i)WSD-' -and $ff.Name -ne 'Recipe.psm1') { $bad += ($ff.Name + ' mentions a WSD port') }
    if ($t -match '\$env:PI_|GetEnvironmentVariable\(.PI_') { $bad += ($ff.Name + ' env switch') }
}
$bat = [IO.File]::ReadAllBytes((Join-Path $tool 'Run-PrinterInstaller.bat')); $txt = [Text.Encoding]::ASCII.GetString($bat)
if (([regex]::Matches($txt, "`n")).Count -ne ([regex]::Matches($txt, "`r`n")).Count) { $bad += 'bat not CRLF' }
Check ($bad.Count -eq 0) ('pure ASCII, no BOM, no env switches, .bat CRLF ' + ($bad -join '; '))

# ---------------------------------------------------------------------------------------------
Clear-PiOsOverride
try { Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
Write-Host ''
Write-Host ('{0} passed, {1} failed' -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
if ($script:Fail -gt 0) { exit 1 }
exit 0
