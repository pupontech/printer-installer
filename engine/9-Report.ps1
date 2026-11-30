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
    param($Plan, [string]$Id)
    $o = Get-PiPlanOption $Plan $Id
    if ($null -eq $o) { return '' }
    return [string](Get-PiProp $o 'Method' '')
}

try {
    $RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage '9-Report'
    $plan = Read-PiJson -Path (Join-Path $RunRoot 'plan.json')
    $device = Read-PiJson -Path (Join-Path $RunRoot 'device.json')
    $pc = Read-PiJson -Path (Join-Path $RunRoot 'pc.json')
    $state = Read-PiJson -Path (Join-Path $RunRoot 'state.json')
    if ($null -eq $plan) { Exit-Pi -Code BadInput -Message 'plan.json is missing' }
    $succeeded = -1
    if ($null -ne $state) { $succeeded = [int](Get-PiProp $state 'Succeeded' -1) }
    $pp = Get-PiProp $plan 'Printer'
    $pcName = [string](Get-PiProp $pc 'ComputerName' $env:COMPUTERNAME)
    $printerText = ('{0} {1}' -f (Get-PiProp $pp 'Vendor' ''), (Get-PiProp $pp 'Model' '')).Trim()
    $undoCmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" -RunRoot "{1}"' -f (Join-Path $PSScriptRoot 'Undo.ps1'), $RunRoot

    if ($succeeded -lt 0) {
        Write-PiJson -Path (Join-Path $RunRoot 'result.json') -Object ([pscustomobject][ordered]@{
                SchemaVersion = 1; Ok = $false; Queue = ''; PrintMethod = ''; ScanMethod = ''; Attempt = -1; TestPage = 'Skipped'; ScannerListed = $null
                Recipe = ''; Pushable = $false; PushNotes = ''; Reminders = @(); UndoCommand = $undoCmd })
        [IO.File]::WriteAllText((Join-Path $RunRoot 'report.txt'), ("Printer Installer report`r`nPC: {0}`r`nPrinter: {1}`r`n`r`nNothing was installed: every attempt failed and was undone. See run.log.`r`n" -f $pcName, $printerText), (New-Object Text.UTF8Encoding $false))
        Exit-Pi -Code Ok -Message 'No successful attempt; wrote a short report.'
    }

    $att = Get-PiPlanAttempt $plan $succeeded
    $printId = [string](Get-PiProp $att 'Print' ''); $scanId = [string](Get-PiProp $att 'Scan' '')
    $printMethod = Get-PiMethodName $plan $printId
    $scanMethod = ''; if ($scanId) { $scanMethod = Get-PiMethodName $plan $scanId }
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

    # why this method
    $why = @()
    foreach ($r in @(ConvertTo-PiArray (Get-PiProp $plan 'Reasons'))) {
        if ([string](Get-PiProp $r 'Verdict' '') -eq 'Chosen' -and (@($printId, $scanId) -contains [string](Get-PiProp $r 'OptionId' ''))) {
            $why += ('  - {0}: {1}' -f (Get-PiProp $r 'Track' ''), (Get-PiProp $r 'Reason' ''))
        }
    }
    if ($succeeded -gt 0) { $why += ('  - The first {0} plan(s) failed their test and were undone; this is fallback number {0}.' -f $succeeded) }

    $L = New-Object Collections.Generic.List[string]
    $L.Add('Printer Installer report'); $L.Add('========================')
    $L.Add(('PC           : {0}' -f $pcName)); $L.Add(('Printer      : {0}  ({1})' -f $printerText, $(if ($conn -eq 'Shared') { [string](Get-PiProp $pp 'SharePath' '') } elseif ($addr) { $addr } else { $conn })))
    $L.Add(('Queue        : {0}' -f $queue)); $L.Add(('Print method : {0}' -f $printMethod))
    if ($scanId) { $L.Add(('Scan method  : {0}' -f $scanMethod)) } else { $L.Add('Scan method  : none (no scanner, or print only)') }
    $L.Add(''); $L.Add('Why this method:'); foreach ($x in $why) { $L.Add($x) }
    $L.Add(''); $L.Add('Test results:')
    foreach ($c in @(ConvertTo-PiArray (Get-PiProp $test 'Checks'))) { $L.Add(('  - {0}: {1}{2}' -f $c.Name, $(if ($c.Ok) { 'OK' } else { 'FAILED' }), $(if ($c.Detail) { ' (' + $c.Detail + ')' } else { '' }))) }
    $L.Add(''); $L.Add('What this run created (kept):')
    foreach ($i in @(Get-PiCreated -RunRoot $RunRoot -Attempt $succeeded)) { if (-not (Get-PiProp $i 'Removed' $false)) { $L.Add(('  - {0}: {1}' -f $i.Kind, $i.Name)) } }
    $L.Add(''); $L.Add('To undo everything this run installed:'); $L.Add('  ' + $undoCmd)
    if ($reminders.Count -gt 0) { $L.Add(''); $L.Add('Reminders:'); foreach ($x in $reminders) { $L.Add('  - ' + $x) } }
    $L.Add(''); $L.Add(('Other PCs: {0}' -f $(if ($rec.Pushable) { 'this install can be pushed (recipe\recipe.json).' } else { 'cannot be pushed live. ' + $rec.PushNotes })))
    $L.Add(('Run folder: {0}' -f $RunRoot))
    [IO.File]::WriteAllText((Join-Path $RunRoot 'report.txt'), (($L.ToArray() -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))

    # Trello job card text: no passwords, no internal paths beyond the run folder
    $J = New-Object Collections.Generic.List[string]
    $J.Add(('Printer installed on {0}' -f $pcName))
    $J.Add(('Printer: {0}{1}' -f $printerText, $(if ($addr) { ' (' + $addr + ')' } else { '' })))
    $J.Add(('Method: {0}{1}' -f $printMethod, $(if ($scanMethod) { ' + scan: ' + $scanMethod } else { '' })))
    $J.Add(('Queue: {0}' -f $queue))
    $J.Add(('Result: installed; test page {0}{1}' -f $testPage, $(if ($null -ne $scannerListed) { '; scanner ' + $(if ($scannerListed) { 'listed' } else { 'NOT listed' }) } else { '' })))
    if ($conn -eq 'Network' -and $addr) { $J.Add(('To do: reserve {0} in the router.' -f $addr)) }
    $J.Add(('Run folder: {0}' -f $RunRoot))
    [IO.File]::WriteAllText((Join-Path $RunRoot 'jobcard.txt'), (($J.ToArray() -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))

    Write-PiLog ('Report: ' + (Join-Path $RunRoot 'report.txt')) -Show
    Exit-Pi -Code Ok -Message 'Report written.'
} catch {
    Exit-Pi -Code Error -Message ('9-Report failed: ' + $_.Exception.Message)
}
