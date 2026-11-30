# Install-WithFallback.ps1 - shows the plan, asks ApprovePlan, then tries each plan attempt in order:
# 5-Get, 6-Install, 7-Configure, 8-Test as child powershell.exe processes (stdin/stdout inherited so their
# questions reach the technician / the window). A failed stage or a failed test undoes ONLY that attempt
# (Undo.ps1 -Attempt n) and moves on. 9-Report is a separate step run by the launcher / window.
# Exit: 0 Ok, 3 Declined, 4 NeedsInput, 5 AllFailed, 2 BadInput, 1 Error.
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
    if (-not (Test-Path -LiteralPath $path)) { throw "stage script not found: $path" }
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

try {
    $script:Root = Initialize-PiRun -RunRoot $RunRoot -Stage 'Install-WithFallback'
    $plan = Read-PiJson -Path (Join-Path $script:Root 'plan.json')
    if ($null -eq $plan) { Exit-Pi -Code BadInput -Message 'plan.json is missing or not valid' }
    $policy = Get-PiPolicy
    $attempts = @(ConvertTo-PiArray (Get-PiProp $plan 'Attempts'))
    $max = [int](Get-PiProp $policy 'MaxAttempts' 4)
    if ($attempts.Count -gt $max) { $attempts = @($attempts | Select-Object -First $max) }
    if ($attempts.Count -eq 0) { Exit-Pi -Code NeedsInput -Message 'The plan has no install method to try.' }

    # ----- plan summary -----
    $pp = Get-PiProp $plan 'Printer'
    Write-Host ''
    Write-Host 'PLAN' -ForegroundColor Cyan
    Write-Host ('  Printer    : {0} {1}  ({2} {3})' -f (Get-PiProp $pp 'Vendor' ''), (Get-PiProp $pp 'Model' ''), (Get-PiProp $pp 'Connection' ''), $(if (Get-PiProp $pp 'Address' '') { Get-PiProp $pp 'Address' '' } else { Get-PiProp $pp 'SharePath' '' }))
    Write-Host ('  Queue name : {0}' -f (Get-PiProp $plan 'QueueName' ''))
    $first = $attempts[0]
    foreach ($track in @('Print', 'Scan')) {
        $id = [string](Get-PiProp $first $track '')
        if (-not $id) { if ($track -eq 'Scan') { Write-Host '  Scan       : none' }; continue }
        $o = $null
        foreach ($x in @(ConvertTo-PiArray (Get-PiProp $plan 'Options'))) { if ([string](Get-PiProp $x 'Id' '') -eq $id) { $o = $x } }
        Write-Host ('  {0,-10} : {1}  [{2}]' -f $track, $id, $(if ($o) { Get-PiProp $o 'Method' '' } else { '' }))
        foreach ($r in @(ConvertTo-PiArray (Get-PiProp $plan 'Reasons'))) {
            if ([string](Get-PiProp $r 'OptionId' '') -eq $id -and [string](Get-PiProp $r 'Verdict' '') -eq 'Chosen') { Write-Host ('               why: {0}' -f (Get-PiProp $r 'Reason' '')) }
        }
    }
    if ($attempts.Count -gt 1) {
        Write-Host '  Fallbacks (tried in this order if a test fails):'
        for ($i = 1; $i -lt $attempts.Count; $i++) {
            Write-Host ('    {0}. print {1}{2}' -f $i, (Get-PiProp $attempts[$i] 'Print' ''), $(if (Get-PiProp $attempts[$i] 'Scan' '') { ', scan ' + (Get-PiProp $attempts[$i] 'Scan' '') } else { '' }))
        }
    } else { Write-Host '  Fallbacks  : none' }
    $needs = @(ConvertTo-PiArray (Get-PiProp $plan 'UserInputNeeded'))
    if ($needs.Count -gt 0) {
        Write-Host '  You will be asked:'
        foreach ($n in $needs) { Write-Host ('    - {0}' -f (Get-PiProp $n 'Text' '')) }
    }
    Write-Host ''
    $ans = Read-PiAnswer -Question 'Install the printer as planned? [y/N] '
    if ($ans -ine 'y') { Exit-Pi -Code Declined -Message 'Not approved; nothing was changed.' }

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
        Write-PiLog ('=== attempt {0}: print {1}, scan {2}' -f $n, (Get-PiProp $attempts[$ai] 'Print' ''), (Get-PiProp $attempts[$ai] 'Scan' '')) -Show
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
            Exit-Pi -Code Ok -Message ('Attempt {0} succeeded.' -f $n)
        }
        # failed: undo ONLY this attempt, then decide what next
        Write-PiLog ('attempt {0} stopped at {1} (exit {2}); undoing it' -f $n, $failedStage, $failCode) -Level Warn -Show
        $uc = Invoke-PiStage -Script 'Undo.ps1' -ScriptArgs @('-RunRoot', $script:Root, '-Attempt', [string]$n)
        if ($uc -ne 0) { Write-PiLog 'Undo reported a problem; check run.log before trusting the next attempt.' -Level Warn -Show }
        $state.Attempts[$ai].Outcome = 'Undone'; $state.Attempts[$ai].FailedStage = $failedStage
        $state.Attempts[$ai].Message = ('{0} exit {1}' -f $failedStage, $failCode)
        Save-PiState $state
        if ($failCode -eq 3 -or $failCode -eq 4) { $stop = $failCode; break }
    }
    if ($null -ne $stop) {
        if ($stop -eq 3) { Exit-Pi -Code Declined -Message 'Stopped; the attempt was undone.' }
        Exit-Pi -Code NeedsInput -Message 'Stopped; the attempt was undone.'
    }
    Exit-Pi -Code AllFailed -Message 'Every install method failed its test and was undone. See run.log.'
} catch {
    Exit-Pi -Code Error -Message ('Install-WithFallback failed: ' + $_.Exception.Message)
}
