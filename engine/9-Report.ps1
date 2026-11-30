# 9-Report.ps1 - result.json, report.txt, jobcard.txt and the recipe (recipe\recipe.json + recipe\package\)
# for the attempt that succeeded (state.json "Succeeded"). Changes nothing on the PC.
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$RunRoot)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Recipe.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Install.Helpers.psm1') -Force -DisableNameChecking

function Get-PiMethodName {
    # The Method value stored in result.json (not shown on screen).
    param($Plan, [string]$Id)
    $o = Get-PiPlanOption $Plan $Id
    if ($null -eq $o) { return '' }
    return [string](Get-PiProp $o 'Method' '')
}

function Get-PiMethodWords {
    # The same option in words, for the report and the job card.
    param($Plan, [string]$Id)
    $o = Get-PiPlanOption $Plan $Id
    if ($null -eq $o) { return '' }
    return (Get-PiOptionText $o)
}

try {
    $RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage '9-Report'
    $plan = Read-PiJson -Path (Join-Path $RunRoot 'plan.json')
    $device = Read-PiJson -Path (Join-Path $RunRoot 'device.json')
    $pc = Read-PiJson -Path (Join-Path $RunRoot 'pc.json')
    $state = Read-PiJson -Path (Join-Path $RunRoot 'state.json')
    if ($null -eq $plan) { Exit-Pi -Code BadInput -Message 'There is no install plan yet. Run the steps again from the start.' }
    $succeeded = -1
    if ($null -ne $state) { $succeeded = [int](Get-PiProp $state 'Succeeded' -1) }
    $pp = Get-PiProp $plan 'Printer'
    $pcName = [string](Get-PiProp $pc 'ComputerName' $env:COMPUTERNAME)
    $printerText = Get-PiPrinterText $pp
    $undoCmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" -RunRoot "{1}"' -f (Join-Path $PSScriptRoot 'Undo.ps1'), $RunRoot

    if ($succeeded -lt 0) {
        Write-PiJson -Path (Join-Path $RunRoot 'result.json') -Object ([pscustomobject][ordered]@{
                SchemaVersion = 1; Ok = $false; Queue = ''; PrintMethod = ''; ScanMethod = ''; Attempt = -1; TestPage = 'Skipped'; ScannerListed = $null
                Recipe = ''; Pushable = $false; PushNotes = ''; Reminders = @(); UndoCommand = $undoCmd })
        $none = @('Printer installation report', ('PC: ' + $pcName), ('Printer: ' + $printerText), '',
            'Nothing was installed: none of the ways worked, and everything that was tried has been removed.',
            'The log file in the run folder has the details.', ('Run folder: ' + $RunRoot))
        [IO.File]::WriteAllText((Join-Path $RunRoot 'report.txt'), (($none -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))
        Exit-Pi -Code Ok -Message 'Nothing was installed, so the report is short.'
    }

    $att = Get-PiPlanAttempt $plan $succeeded
    $printId = [string](Get-PiProp $att 'Print' ''); $scanId = [string](Get-PiProp $att 'Scan' '')
    $printMethod = Get-PiMethodName $plan $printId
    $scanMethod = ''; if ($scanId) { $scanMethod = Get-PiMethodName $plan $scanId }
    $printWords = Get-PiMethodWords $plan $printId
    $scanWords = ''; if ($scanId) { $scanWords = Get-PiMethodWords $plan $scanId }
    $test = Read-PiJson -Path (Join-Path $RunRoot ('test-attempt-{0}.json' -f $succeeded))
    $queue = [string](Get-PiProp $test 'Queue' '')
    if (-not $queue) { $queue = Resolve-PiAttemptQueue -RunRoot $RunRoot -Attempt $succeeded -Device $device -Plan $plan }
    $testPage = [string](Get-PiProp $test 'TestPage' 'Skipped')
    $scannerListed = Get-PiProp $test 'ScannerListed' $null
    $warnings = @(ConvertTo-PiArray (Get-PiProp $test 'Warnings'))

    $rec = New-PiRecipe -RunRoot $RunRoot -Attempt $succeeded -Plan $plan -Device $device -Pc $pc -QueueName $queue

    $reminders = @()
    $conn = [string](Get-PiProp $pp 'Connection' 'Network'); $addr = [string](Get-PiProp $pp 'Address' '')
    if ($conn -eq 'Network' -and $addr) { $reminders += ('Reserve {0} in the router (DHCP reservation), so the printer keeps its address.' -f $addr) }
    $userTasks = @(Get-PiCreated -RunRoot $RunRoot -Attempt $succeeded | Where-Object { [string]$_.Kind -eq 'UserTask' })
    foreach ($t in $userTasks) { $reminders += ('The default printer is set for {0} at their next sign-in.' -f (Get-PiProp (Get-PiProp $t 'Detail') 'User' 'the user')) }
    if ($conn -eq 'Shared') { $reminders += 'The shared printer shows for each user of this PC at their next sign-in.' }
    foreach ($w in $warnings) { $reminders += [string]$w }

    Write-PiJson -Path (Join-Path $RunRoot 'result.json') -Object ([pscustomobject][ordered]@{
            SchemaVersion = 1; Ok = $true; Queue = $queue; PrintMethod = $printMethod; ScanMethod = $scanMethod; Attempt = $succeeded
            TestPage = $testPage; ScannerListed = $scannerListed; Recipe = 'recipe\recipe.json'
            Pushable = [bool]$rec.Pushable; PushNotes = [string]$rec.PushNotes; Reminders = @($reminders); UndoCommand = $undoCmd })

    # why this way
    $why = @()
    foreach ($r in @(ConvertTo-PiArray (Get-PiProp $plan 'Reasons'))) {
        if ([string](Get-PiProp $r 'Verdict' '') -eq 'Chosen' -and (@($printId, $scanId) -contains [string](Get-PiProp $r 'OptionId' ''))) {
            $trk = 'Printing'; if ([string](Get-PiProp $r 'Track' '') -eq 'Scan') { $trk = 'Scanning' }
            $why += ('  - {0}: {1}' -f $trk, (Get-PiProp $r 'Reason' ''))
        }
    }
    if ($succeeded -gt 0) { $why += ('  - {0} earlier way(s) did not pass their test and were removed before this one.' -f $succeeded) }

    $L = New-Object Collections.Generic.List[string]
    $L.Add('Printer installation report'); $L.Add('')
    $L.Add(('PC: {0}' -f $pcName)); $L.Add(('Printer: {0}' -f $printerText))
    $L.Add(('Printer name in Windows: {0}' -f $queue)); $L.Add(('Prints with: {0}' -f $printWords))
    if ($scanId) { $L.Add(('Scans with: {0}' -f $scanWords)) } else { $L.Add('Scanner: none (the printer has no scanner, or only printing was asked for)') }
    if ($why.Count -gt 0) { $L.Add(''); $L.Add('Why this way:'); foreach ($x in $why) { $L.Add($x) } }
    $L.Add(''); $L.Add('Test results:')
    foreach ($c in @(ConvertTo-PiArray (Get-PiProp $test 'Checks'))) { $L.Add(('  - {0}: {1}{2}' -f $c.Name, $(if ($c.Ok) { 'yes' } else { 'PROBLEM' }), $(if ($c.Detail -and -not $c.Ok) { ' (' + $c.Detail + ')' } else { '' }))) }
    $L.Add(''); $L.Add('What was installed (and is still here):')
    foreach ($i in @(Get-PiCreated -RunRoot $RunRoot -Attempt $succeeded)) { if (-not (Get-PiProp $i 'Removed' $false)) { $L.Add('  - ' + (Get-PiCreatedText $i)) } }
    $L.Add(''); $L.Add('To remove everything this run installed, run this command:'); $L.Add('  ' + $undoCmd)
    if ($reminders.Count -gt 0) { $L.Add(''); $L.Add('Remember:'); foreach ($x in $reminders) { $L.Add('  - ' + $x) } }
    $L.Add(''); $L.Add($(if ($rec.Pushable) { 'Other PCs: this install can be copied to other PCs.' } else { 'Other PCs: this install cannot be pushed to other PCs from here. ' + $rec.PushNotes }))
    $L.Add(('Run folder: {0}' -f $RunRoot))
    [IO.File]::WriteAllText((Join-Path $RunRoot 'report.txt'), (($L.ToArray() -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))

    # Trello job card text: short, no passwords
    $J = New-Object Collections.Generic.List[string]
    $J.Add(('Printer installed on {0}' -f $pcName))
    $J.Add(('Printer: {0}' -f $printerText))
    $J.Add(('Name in Windows: {0}' -f $queue))
    $J.Add(('Installed with: {0}{1}' -f $printWords, $(if ($scanWords) { '; scanner: ' + $scanWords } else { '' })))
    $tp = 'test page printed'; if ($testPage -eq 'Failed') { $tp = 'test page did NOT print' } elseif ($testPage -ne 'Printed') { $tp = 'no test page' }
    $J.Add(('Result: {0}{1}' -f $tp, $(if ($null -ne $scannerListed) { '; scanner ' + $(if ($scannerListed) { 'found' } else { 'NOT found' }) } else { '' })))
    if ($conn -eq 'Network' -and $addr) { $J.Add(('To do: reserve {0} in the router.' -f $addr)) }
    [IO.File]::WriteAllText((Join-Path $RunRoot 'jobcard.txt'), (($J.ToArray() -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))

    Write-PiLog ('The report is saved here: ' + (Join-Path $RunRoot 'report.txt')) -Show
    Exit-Pi -Code Ok -Message 'Done.'
} catch {
    Write-PiLog ('9-Report failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'The report could not be written. The details are in the log file in the run folder.'
}
