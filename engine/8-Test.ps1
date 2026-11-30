# 8-Test.ps1 - checks the attempt: port reachable, queue exists and is not in error, test page (watched
# until the job leaves the queue), scanner listed. Writes test-attempt-<n>.json.
# Exit TestFailed (7) when printing fails. A scanner that is not listed makes the attempt fail ONLY when the
# plan still has a later attempt with a different scan option to try; otherwise it is a warning (a working
# printer is not thrown away for its scanner).
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RunRoot,
    [Parameter(Mandatory = $true)][int]$Attempt,
    [switch]$NoTestPage
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Recipe.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Install.Helpers.psm1') -Force -DisableNameChecking

$checks = @(); $warnings = @()
function Add-Check {
    # Name = what was checked, in words (it goes into test-attempt-<n>.json and the report). OkText / FailText = the
    # console line. Detail = extra, technical or plain, for the log and the report.
    param([string]$Name, [bool]$Ok, [string]$Detail = '', [string]$OkText = '', [string]$FailText = '')
    $script:checks += [pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail }
    Write-PiLog ('check {0}: {1}{2}' -f $Name, $(if ($Ok) { 'OK' } else { 'FAILED' }), $(if ($Detail) { ' - ' + $Detail } else { '' }))
    if ($Ok) { if (-not $OkText) { $OkText = $Name + '.' }; Write-PiLog $OkText -Level Ok -Show }
    else { if (-not $FailText) { $FailText = 'Problem: ' + $Name + '.' }; Write-PiLog $FailText -Level Error -Show }
}

try {
    $RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage ('8-Test attempt ' + $Attempt)
    $plan = Read-PiJson -Path (Join-Path $RunRoot 'plan.json')
    $device = Read-PiJson -Path (Join-Path $RunRoot 'device.json')
    if ($null -eq $plan) { Exit-Pi -Code BadInput -Message 'There is no install plan yet. Run the steps again from the start.' }
    $att = Get-PiPlanAttempt $plan $Attempt
    if ($null -eq $att) { Exit-Pi -Code BadInput -Message 'The install plan does not have this try.' }
    $pp = Get-PiProp $plan 'Printer'
    $conn = [string](Get-PiProp $pp 'Connection' (Get-PiProp $device 'Connection' 'Network'))
    $addr = [string](Get-PiProp $pp 'Address' (Get-PiProp $device 'Address' ''))
    $vendor = [string](Get-PiProp $pp 'Vendor' ''); $model = [string](Get-PiProp $pp 'Model' '')
    $po = Get-PiPlanOption $plan ([string](Get-PiProp $att 'Print' ''))
    $method = [string](Get-PiProp $po 'Method' '')

    $queue = Resolve-PiAttemptQueue -RunRoot $RunRoot -Attempt $Attempt -Device $device -Plan $plan
    $printOk = $true

    Write-PiLog 'Testing the printer...' -Show
    # 1 port reachable (network printers)
    if ($conn -eq 'Network' -and $addr) {
        $port = 9100
        if ($method -eq 'Ipp') { $port = 631 }
        else {
            $stepsDoc = Read-PiJson -Path (Join-Path $RunRoot ('steps-attempt-{0}.json' -f $Attempt))
            foreach ($s in @(ConvertTo-PiArray (Get-PiProp $stepsDoc 'Steps'))) {
                if ([string](Get-PiProp $s 'Kind' '') -eq 'AddTcpIpPort') { $port = [int](Get-PiProp $s 'PortNumber' 9100) }
            }
        }
        $reach = Test-PiTcpPort -HostName $addr -Port $port -TimeoutMs 3000
        Add-Check 'The printer answers on the network' $reach $(if ($reach) { ('{0}:{1}' -f $addr, $port) } else { 'it may be switched off, have another address, or be blocked' }) `
            -OkText 'The printer answers on the network.' -FailText ('The printer does not answer at {0}. It may be switched off, have a different address, or something is blocking the connection.' -f $addr)
        if (-not $reach) { $printOk = $false }
    }

    # 2 queue exists and is healthy
    $testPage = 'Skipped'
    if (-not $queue) {
        Add-Check 'The printer is set up in Windows' $false 'the printer could not be found' -FailText 'The printer could not be found in Windows.'
        $printOk = $false
    } else {
        $q = Invoke-PiOs 'GetPrinter' @{ Name = $queue }
        if ($null -eq $q) {
            # A per-machine connection does not show for the elevated admin until the next sign-in.
            if ($queue.StartsWith('\\') -and (Invoke-PiOs 'GetMachineConnection' @{ Path = $queue })) {
                Add-Check 'The shared printer is connected' $true 'it shows for each user at their next sign-in' -OkText 'The shared printer is connected. It shows for each user the next time they sign in.'
                $warnings += 'The shared printer appears for each user at their next sign-in, so no test page was sent.'
                $NoTestPage = [switch]$true
            } else {
                Add-Check 'The printer is set up in Windows' $false ("'{0}' is not on this PC" -f $queue) -FailText 'The printer could not be found in Windows.'; $printOk = $false
            }
        } else {
            $st = [string](Invoke-PiOs 'GetPrinterStatus' @{ Name = $queue })
            $bad = ($st -match 'Error|Offline|PaperJam|PaperOut|NoToner|DoorOpen|NotAvailable')
            Add-Check 'The printer is set up in Windows and reports no errors' (-not $bad) ('status ' + $st) `
                -OkText 'The printer is set up in Windows and reports no errors.' -FailText ('Windows reports a problem with the printer ({0}). Check paper, toner and covers.' -f $st)
            if ($bad) { $printOk = $false }
        }
        # 3 test page
        if ($printOk -and -not $NoTestPage) {
            try {
                $rc = [int](Invoke-PiOs 'PrintTestPage' @{ Queue = $queue })
                if ($rc -ne 0) { throw "PrintTestPage returned $rc" }
                Write-PiLog 'Printing a test page. This can take up to a minute and a half...' -Show
                $w = Wait-PiTestPageJob -Queue $queue
                $testPage = $w.Result
                Add-Check 'Test page' ($w.Result -eq 'Printed') $w.Detail -OkText 'Test page printed.' -FailText ('The test page did not print: {0}.' -f $w.Detail)
                if ($w.Result -ne 'Printed') { $printOk = $false }
            } catch {
                $testPage = 'Failed'
                Add-Check 'Test page' $false $_.Exception.Message -FailText 'The test page could not be sent to the printer.'
                $printOk = $false
            }
        } elseif ($printOk -and $NoTestPage) {
            Write-PiLog 'No test page was printed (skipped).' -Show
        }
    }

    # 4 scanner
    $scannerListed = $null
    $scanId = [string](Get-PiProp $att 'Scan' '')
    if ($scanId) {
        $scannerListed = [bool](Test-PiScannerListed -Vendor $vendor -Model $model)
        Add-Check 'The scanner is known to Windows' $scannerListed $(if (-not $scannerListed) { 'not in the WIA / imaging device list' } else { '' }) `
            -OkText 'The scanner is known to Windows.' -FailText 'Windows does not list the scanner yet.'
    }

    $scanFailsAttempt = $false
    if ($scanId -and $scannerListed -eq $false) {
        $later = @(ConvertTo-PiArray (Get-PiProp $plan 'Attempts') | Where-Object { [int](Get-PiProp $_ 'Index' -1) -gt $Attempt -and [string](Get-PiProp $_ 'Scan' '') -and [string](Get-PiProp $_ 'Scan' '') -ine $scanId })
        if ($later.Count -gt 0) { $scanFailsAttempt = $true }
        else { $warnings += 'Windows does not list the scanner and there is no other way to try. The printer works; check scanning by hand.' }
    }

    $ok = ($printOk -and -not $scanFailsAttempt)
    Write-PiJson -Path (Join-Path $RunRoot ('test-attempt-{0}.json' -f $Attempt)) -Object ([pscustomobject][ordered]@{
            SchemaVersion = 1; Attempt = $Attempt; Ok = $ok; PrintOk = $printOk; Queue = $queue; TestPage = $testPage
            ScannerListed = $scannerListed; ScanFailedAttempt = $scanFailsAttempt; Checks = @($checks); Warnings = @($warnings) })
    foreach ($w in $warnings) { Write-PiLog $w -Level Warn -Show }
    if (-not $ok) { Exit-Pi -Code TestFailed -Message 'The printer did not pass its test.' }
    Exit-Pi -Code Ok -Message 'The printer passed its test.'
} catch {
    Write-PiLog ('8-Test failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'Something unexpected went wrong while testing the printer. The details are in the log file in the run folder.'
}
