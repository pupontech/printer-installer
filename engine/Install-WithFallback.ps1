# Install-WithFallback.ps1 - shows the plan, asks ApprovePlan, then tries each plan attempt in order:
# 5-Get, 6-Install, 7-Configure, 8-Test as child powershell.exe processes (stdin/stdout inherited so their
# questions reach the technician / the window). A failed stage or a failed test undoes ONLY that attempt
# (Undo.ps1 -Attempt n) and moves on. 9-Report is a separate step run by the launcher / window.
# Exit: 0 Ok, 3 Declined, 4 NeedsInput, 5 AllFailed, 2 BadInput, 1 Error.
# Everything printed is plain English (CONTRACTS.md "Console text"): no option ids, no Method names, tries
# counted from 1. Technical detail goes to run.log only.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RunRoot,
    [string]$PackagePath = '',
    [switch]$NoTestPage
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking

function Invoke-PiStage {
    # Runs one engine script as a child process; returns its exit code.
    param([string]$Script, [string[]]$ScriptArgs)
    $path = Join-Path $PSScriptRoot $Script
    if (-not (Test-Path -LiteralPath $path)) { throw ('stage script not found: ' + $path) }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $path
    foreach ($a in $ScriptArgs) {
        if ($a.StartsWith('-')) { $argLine += ' ' + $a } else { $argLine += ' "' + $a + '"' }
    }
    Write-PiLog ('running {0} {1}' -f $Script, ($ScriptArgs -join ' '))
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -NoNewWindow -Wait -PassThru
    $code = [int]$p.ExitCode
    Write-PiLog ('{0} exit {1}' -f $Script, $code)
    return $code
}

function Save-PiState {
    param($State)
    Write-PiJson -Path (Join-Path $script:Root 'state.json') -Object $State
}

function Get-PlanOption {
    param($Plan, [string]$Id)
    foreach ($x in @(ConvertTo-PiArray (Get-PiProp $Plan 'Options'))) { if ([string](Get-PiProp $x 'Id' '') -eq $Id) { return $x } }
    return $null
}

function Get-PlanTryText {
    # One try in words: "the manufacturer's driver for this model" (+ "; scanner: ...").
    param($Plan, $Attempt)
    $t = Get-PiOptionText (Get-PlanOption $Plan ([string](Get-PiProp $Attempt 'Print' '')))
    $sid = [string](Get-PiProp $Attempt 'Scan' '')
    if ($sid) { $t += '; scanner: ' + (Get-PiOptionText (Get-PlanOption $Plan $sid)) }
    return $t
}

function Write-PlanDownloadPage {
    # Hand-off option: print the page the technician must open. The window turns this exact line into a button.
    param($Option)
    if ($null -eq $Option -or [string](Get-PiProp $Option 'Source' '') -ne 'Handoff') { return }
    $u = [string](Get-PiProp (Get-PiProp $Option 'Package') 'SupportUrl' '')
    if ($u -match '^https://' -and $script:ShownPages -notcontains $u) {
        $script:ShownPages += $u
        Write-Host ('  Download page: ' + $u)
    }
}

try {
    $script:Root = Initialize-PiRun -RunRoot $RunRoot -Stage 'Install-WithFallback'
    $script:ShownPages = @()
    $plan = Read-PiJson -Path (Join-Path $script:Root 'plan.json')
    if ($null -eq $plan) { Exit-Pi -Code BadInput -Message 'There is no install plan yet. Run the steps again from the start.' }
    $policy = Get-PiPolicy
    $attempts = @(ConvertTo-PiArray (Get-PiProp $plan 'Attempts'))
    $max = [int](Get-PiProp $policy 'MaxAttempts' 4)
    if ($attempts.Count -gt $max) { $attempts = @($attempts | Select-Object -First $max) }
    if ($attempts.Count -eq 0) { Exit-Pi -Code NeedsInput -Message 'There is no way to install this printer here. Nothing was changed.' }

    # ----- plan summary -----
    $pp = Get-PiProp $plan 'Printer'
    $first = $attempts[0]
    Write-Host ''
    Write-Host ('The plan for {0}:' -f (Get-PiPrinterText $pp)) -ForegroundColor Cyan
    Write-Host ('  Printer name in Windows: {0}' -f (Get-PiProp $plan 'QueueName' ''))
    $printId = [string](Get-PiProp $first 'Print' '')
    $po = Get-PlanOption $plan $printId
    Write-Host ('  Print with: {0}' -f (Get-PiOptionText $po))
    foreach ($r in @(ConvertTo-PiArray (Get-PiProp $plan 'Reasons'))) {
        if ([string](Get-PiProp $r 'OptionId' '') -eq $printId -and [string](Get-PiProp $r 'Verdict' '') -eq 'Chosen') {
            $rt = [string](Get-PiProp $r 'Reason' '')
            if ($rt) { Write-Host ('  Why: {0}' -f $rt) }
        }
    }
    Write-PlanDownloadPage $po
    $scanId = [string](Get-PiProp $first 'Scan' '')
    if ($scanId) {
        $so = Get-PlanOption $plan $scanId
        Write-Host ('  Scanner: {0}' -f (Get-PiOptionText $so))
        Write-PlanDownloadPage $so
    } else { Write-Host '  Scanner: none' }
    if ($attempts.Count -gt 1) {
        Write-Host '  If that fails, try next:'
        for ($i = 1; $i -lt $attempts.Count; $i++) { Write-Host ('    {0}. {1}' -f $i, (Get-PlanTryText $plan $attempts[$i])) }
        for ($i = 1; $i -lt $attempts.Count; $i++) {
            Write-PlanDownloadPage (Get-PlanOption $plan ([string](Get-PiProp $attempts[$i] 'Print' '')))
            Write-PlanDownloadPage (Get-PlanOption $plan ([string](Get-PiProp $attempts[$i] 'Scan' '')))
        }
    } else { Write-Host '  If that fails, try next: nothing else' }
    $needs = @(ConvertTo-PiArray (Get-PiProp $plan 'UserInputNeeded'))
    if ($needs.Count -gt 0) {
        Write-Host '  You will be asked to:'
        foreach ($n in $needs) { Write-Host ('    - {0}' -f (Get-PiProp $n 'Text' '')) }
    }
    Write-Host ''
    $ans = Read-PiAnswer -Question 'Install the printer as planned? [y/N] '
    if ($ans -ine 'y') { Exit-Pi -Code Declined -Message 'Not approved. Nothing was changed on this PC.' }

    # ----- state -----
    $stateAttempts = @()
    foreach ($a in $attempts) { $stateAttempts += [pscustomobject]@{ Index = [int](Get-PiProp $a 'Index' 0); Outcome = 'Pending'; FailedStage = ''; Message = '' } }
    $state = [pscustomobject]@{ SchemaVersion = 1; CurrentAttempt = 0; Succeeded = -1; Attempts = @($stateAttempts) }
    Save-PiState $state

    $stages = @(
        @{ Name = '5-Get'; Script = '5-Get.ps1' },
        @{ Name = '6-Install'; Script = '6-Install.ps1' },
        @{ Name = '7-Configure'; Script = '7-Configure.ps1' },
        @{ Name = '8-Test'; Script = '8-Test.ps1' }
    )
    $stop = $null
    for ($ai = 0; $ai -lt $attempts.Count; $ai++) {
        $n = [int](Get-PiProp $attempts[$ai] 'Index' $ai)
        $state.CurrentAttempt = $n; Save-PiState $state
        Write-Host ''
        Write-PiLog ('Try {0} of {1}: {2}' -f ($ai + 1), $attempts.Count, (Get-PlanTryText $plan $attempts[$ai])) -Show
        Write-PiLog ('attempt index {0}: print {1}, scan {2}' -f $n, (Get-PiProp $attempts[$ai] 'Print' ''), (Get-PiProp $attempts[$ai] 'Scan' ''))
        $failedStage = ''; $failCode = 0
        foreach ($st in $stages) {
            $stageArgs = @('-RunRoot', $script:Root, '-Attempt', [string]$n)
            if ($st.Name -eq '5-Get' -and $PackagePath) { $stageArgs += @('-PackagePath', $PackagePath) }
            if ($st.Name -eq '8-Test' -and $NoTestPage) { $stageArgs += '-NoTestPage' }
            $code = Invoke-PiStage -Script $st.Script -ScriptArgs $stageArgs
            if ($code -ne 0) { $failedStage = $st.Name; $failCode = $code; break }
        }
        if (-not $failedStage) {
            $state.Attempts[$ai].Outcome = 'Ok'; $state.Succeeded = $n; Save-PiState $state
            Exit-Pi -Code Ok -Message 'The printer is installed and working.'
        }
        # failed: undo ONLY this attempt, then decide what next
        Write-PiLog ('attempt {0} stopped at {1} (exit {2}); undoing it' -f $n, $failedStage, $failCode)
        $why = switch ($failedStage) {
            '5-Get' { 'The driver could not be downloaded or checked.' }
            '6-Install' { 'The printer could not be installed.' }
            '7-Configure' { 'The printer was installed, but its settings could not be applied.' }
            default { 'The printer did not pass its test.' }
        }
        if ($failCode -eq 3) { $why = 'You chose to stop.' } elseif ($failCode -eq 4) { $why = 'Stopped, because an answer was needed.' }
        Write-PiLog $why -Level Warn -Show
        if ($failCode -ne 3 -and $failCode -ne 4 -and $ai + 1 -lt $attempts.Count) {
            Write-PiLog ('Removing what this try installed, then trying the next way: {0}' -f (Get-PlanTryText $plan $attempts[$ai + 1])) -Show
        } else {
            Write-PiLog 'Removing what this try installed.' -Show
        }
        $uc = Invoke-PiStage -Script 'Undo.ps1' -ScriptArgs @('-RunRoot', $script:Root, '-Attempt', [string]$n)
        if ($uc -ne 0) { Write-PiLog 'Some of it could not be removed. Check the printers and drivers on this PC before going on.' -Level Warn -Show }
        $state.Attempts[$ai].Outcome = 'Undone'; $state.Attempts[$ai].FailedStage = $failedStage
        $state.Attempts[$ai].Message = ('{0} exit {1}' -f $failedStage, $failCode)
        Save-PiState $state
        if ($failCode -eq 3 -or $failCode -eq 4) { $stop = $failCode; break }
    }
    if ($null -ne $stop) {
        if ($stop -eq 3) { Exit-Pi -Code Declined -Message 'Stopped. What was installed has been removed.' }
        Exit-Pi -Code NeedsInput -Message 'Stopped. What was installed has been removed.'
    }
    Exit-Pi -Code AllFailed -Message 'None of the ways worked, and everything that was installed has been removed. The details are in the log file in the run folder.'
} catch {
    Write-PiLog ('Install-WithFallback failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'The installer hit an unexpected problem and stopped. The details are in the log file in the run folder.'
}
