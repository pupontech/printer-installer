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
function Add-Check { param([string]$Name, [bool]$Ok, [string]$Detail = '')
    $script:checks += [pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail }
    Write-PiLog ('{0}: {1}{2}' -f $Name, $(if ($Ok) { 'OK' } else { 'FAILED' }), $(if ($Detail) { ' - ' + $Detail } else { '' })) -Level $(if ($Ok) { 'Ok' } else { 'Error' }) -Show
}

try {
    $RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage ('8-Test attempt ' + $Attempt)
    $plan = Read-PiJson -Path (Join-Path $RunRoot 'plan.json')
    $device = Read-PiJson -Path (Join-Path $RunRoot 'device.json')
    if ($null -eq $plan) { Exit-Pi -Code BadInput -Message 'plan.json is missing' }
    $att = Get-PiPlanAttempt $plan $Attempt
    if ($null -eq $att) { Exit-Pi -Code BadInput -Message ("plan.json has no attempt {0}" -f $Attempt) }
    $pp = Get-PiProp $plan 'Printer'
    $conn = [string](Get-PiProp $pp 'Connection' (Get-PiProp $device 'Connection' 'Network'))
    $addr = [string](Get-PiProp $pp 'Address' (Get-PiProp $device 'Address' ''))
    $vendor = [string](Get-PiProp $pp 'Vendor' ''); $model = [string](Get-PiProp $pp 'Model' '')
    $po = Get-PiPlanOption $plan ([string](Get-PiProp $att 'Print' ''))
    $method = [string](Get-PiProp $po 'Method' '')

    $queue = Resolve-PiAttemptQueue -RunRoot $RunRoot -Attempt $Attempt -Device $device -Plan $plan
    $printOk = $true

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
        Add-Check ('Printer answers on {0}:{1}' -f $addr, $port) $reach $(if (-not $reach) { 'switched off, wrong address, or the port is blocked' } else { '' })
        if (-not $reach) { $printOk = $false }
    }

    # 2 queue exists and is healthy
    $testPage = 'Skipped'
    if (-not $queue) {
        Add-Check 'Queue exists' $false 'the queue could not be found'
        $printOk = $false
    } else {
        $q = Invoke-PiOs 'GetPrinter' @{ Name = $queue }
        if ($null -eq $q) {
            # A per-machine connection does not show for the elevated admin until the next sign-in.
            if ($queue.StartsWith('\\') -and (Invoke-PiOs 'GetMachineConnection' @{ Path = $queue })) {
                Add-Check 'Shared queue connection exists (per machine)' $true 'it shows for each user at their next sign-in'
                $warnings += 'The shared printer appears for each user at their next sign-in, so no test page was sent.'
                $NoTestPage = [switch]$true
            } else {
                Add-Check 'Queue exists' $false ("'{0}' is not on this PC" -f $queue); $printOk = $false
            }
        } else {
            $st = [string](Invoke-PiOs 'GetPrinterStatus' @{ Name = $queue })
            $bad = ($st -match 'Error|Offline|PaperJam|PaperOut|NoToner|DoorOpen|NotAvailable')
            Add-Check 'Queue exists and is not in error' (-not $bad) ('status ' + $st)
            if ($bad) { $printOk = $false }
        }
        # 3 test page
        if ($printOk -and -not $NoTestPage) {
            try {
                $rc = [int](Invoke-PiOs 'PrintTestPage' @{ Queue = $queue })
                if ($rc -ne 0) { throw "PrintTestPage returned $rc" }
                Write-PiLog 'test page sent; watching the queue (up to 90 s)' -Show
                $w = Wait-PiTestPageJob -Queue $queue
                $testPage = $w.Result
                Add-Check 'Test page' ($w.Result -eq 'Printed') $w.Detail
                if ($w.Result -ne 'Printed') { $printOk = $false }
            } catch {
                $testPage = 'Failed'
                Add-Check 'Test page' $false $_.Exception.Message
                $printOk = $false
            }
        }
    }

    # 4 scanner
    $scannerListed = $null
    $scanId = [string](Get-PiProp $att 'Scan' '')
    if ($scanId) {
        $scannerListed = [bool](Test-PiScannerListed -Vendor $vendor -Model $model)
        Add-Check 'Scanner is listed by Windows' $scannerListed $(if (-not $scannerListed) { 'not in the WIA / imaging device list' } else { '' })
    }

    $scanFailsAttempt = $false
    if ($scanId -and $scannerListed -eq $false) {
        $later = @(ConvertTo-PiArray (Get-PiProp $plan 'Attempts') | Where-Object { [int](Get-PiProp $_ 'Index' -1) -gt $Attempt -and [string](Get-PiProp $_ 'Scan' '') -and [string](Get-PiProp $_ 'Scan' '') -ine $scanId })
        if ($later.Count -gt 0) { $scanFailsAttempt = $true }
        else { $warnings += 'The scanner is not listed by Windows and there is no other scan option to try. The printer works; check scanning by hand.' }
    }

    $ok = ($printOk -and -not $scanFailsAttempt)
    Write-PiJson -Path (Join-Path $RunRoot ('test-attempt-{0}.json' -f $Attempt)) -Object ([pscustomobject][ordered]@{
            SchemaVersion = 1; Attempt = $Attempt; Ok = $ok; PrintOk = $printOk; Queue = $queue; TestPage = $testPage
            ScannerListed = $scannerListed; ScanFailedAttempt = $scanFailsAttempt; Checks = @($checks); Warnings = @($warnings) })
    foreach ($w in $warnings) { Write-PiLog $w -Level Warn -Show }
    if (-not $ok) { Exit-Pi -Code TestFailed -Message 'This attempt failed its test.' }
    Exit-Pi -Code Ok -Message 'Test passed.'
} catch {
    Exit-Pi -Code Error -Message ('8-Test failed: ' + $_.Exception.Message)
}
