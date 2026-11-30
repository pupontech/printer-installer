# 4-Decide.ps1 - stage 4: pick the best install method pair. Reads device/pc/options.json + policy.json,
# writes plan.json. Changes nothing on the PC and asks nothing. The logic is in Decide.psm1 (pure function).
[CmdletBinding()]
param(
    [string]$RunRoot = '',
    [string]$Prefer = '',
    [switch]$PrintOnly,
    # -Brief: install runs. The full plan is printed once, by Install-WithFallback, right before the approval
    # question, so here only one line is shown. Plan-only runs leave it off and get the full plan here.
    [switch]$Brief
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Decide.psm1') -Force -DisableNameChecking

if (-not $RunRoot) { Exit-Pi -Code BadInput -Message 'The installer was started without a run folder.' }
$RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage '4-Decide'

try {
    $device = Read-PiJson -Path (Join-Path $RunRoot 'device.json')
    $pc = Read-PiJson -Path (Join-Path $RunRoot 'pc.json')
    $options = Read-PiJson -Path (Join-Path $RunRoot 'options.json')
    if ($null -eq $device -or $null -eq $pc) { Exit-Pi -Code BadInput -Message 'The printer has not been identified yet. Run the printer check first.' }
    if ($null -eq $options) { Exit-Pi -Code BadInput -Message 'The ways to install have not been listed yet. Run the options step first.' }
    $policy = Get-PiPolicy

    $plan = Get-PiInstallPlan -Device $device -Pc $pc -Options $options -Policy $policy -Prefer $Prefer -PrintOnly:$PrintOnly -CreatedAt (Get-Date -Format 's')
    Write-PiJson -Path (Join-Path $RunRoot 'plan.json') -Object $plan

    # ---- plain-English summary (no ids, no method names: Get-Pi*Text turn them into words) -------------
    $optById = @{}
    foreach ($o in @(ConvertTo-PiArray (Get-PiProp $options 'Options'))) { $optById[[string](Get-PiProp $o 'Id' '')] = $o }
    foreach ($o in @(ConvertTo-PiArray $plan.Options)) { $optById[[string](Get-PiProp $o 'Id' '')] = $o }
    function Get-IdText { param([string]$Id) if ($optById.ContainsKey($Id)) { return (Get-PiOptionText $optById[$Id]) } return 'another method' }

    $who = Get-PiPrinterText $plan.Printer
    Write-PiLog ('Plan: queue "{0}", print {1}, scan {2}, {3} attempt(s).' -f $plan.QueueName, $plan.Print.Chosen, $plan.Scan.Chosen, @($plan.Attempts).Count)
    if ($Brief -and $plan.Print.Chosen) {
        Write-PiLog ('The plan for {0} is ready. You will see it before anything is installed.' -f $who) -Level Ok -Show
        Exit-Pi -Code Ok
    }
    Write-Host ''
    Write-PiLog ('The plan for {0}:' -f $who) -Level Ok -Show

    if ($plan.Print.Chosen) {
        Write-PiLog ('  Print with: {0}' -f (Get-IdText $plan.Print.Chosen)) -Show
    } else {
        Write-PiLog '  Print with: nothing usable was found.' -Level Warn -Show
    }
    if ($plan.Scan.Chosen) {
        Write-PiLog ('  Scanner: {0}' -f (Get-IdText $plan.Scan.Chosen)) -Show
    } else {
        Write-PiLog ('  Scanner: none. {0}' -f $plan.Scan.NotNeededReason) -Show
    }
    $then = @()
    foreach ($id in @(ConvertTo-PiArray $plan.Print.Fallbacks)) { $then += (Get-IdText ([string]$id)) }
    foreach ($id in @(ConvertTo-PiArray $plan.Scan.Fallbacks)) { $then += ('scanning with ' + (Get-IdText ([string]$id))) }
    if ($then.Count -gt 0) {
        Write-PiLog ('  If that fails: {0}' -f ($then[0])) -Show
        for ($i = 1; $i -lt $then.Count; $i++) { Write-PiLog ('  Then: {0}' -f $then[$i]) -Show }
    }
    if ($plan.QueueName) { Write-PiLog ('  The printer will be named "{0}" in Windows.' -f $plan.QueueName) -Show }

    $need = @(ConvertTo-PiArray $plan.UserInputNeeded)
    if ($need.Count -gt 0) {
        Write-PiLog '  What you will need to do:' -Level Warn -Show
        foreach ($u in $need) { Write-PiLog ('    - {0}' -f $u.Text) -Level Warn -Show }
    }
    # Hand-off options: the page to download from (the window turns this line into a button).
    $urls = @{}
    foreach ($o in @(ConvertTo-PiArray $plan.Options)) {
        if ([string](Get-PiProp $o 'Source' '') -eq 'Handoff') {
            $u = [string](Get-PiProp (Get-PiProp $o 'Package') 'SupportUrl' '')
            if ($u -and -not $urls.ContainsKey($u)) { $urls[$u] = $true; Write-PiLog ('  Download page: {0}' -f $u) -Show }
        }
    }
    foreach ($r in @(ConvertTo-PiArray $plan.Reasons | Where-Object { $_.Verdict -eq 'Excluded' -and $_.Rule })) { Write-PiLog ('  Skipped {0} ({1}): {2}' -f $r.OptionId, $r.Rule, $r.Reason) }

    if (-not $plan.Print.Chosen) {
        Write-PiLog '' -Show
        Write-PiLog 'This printer cannot be installed on this PC with the methods known here.' -Level Warn -Show
        $why = @(ConvertTo-PiArray $plan.Reasons | Where-Object { ($_.Verdict -in 'Excluded', 'NotAvailable') -and $_.Track -ne 'Scan' -and $_.Reason -ne 'Not needed.' })
        foreach ($r in $why) { Write-PiLog ('  - {0}: {1}' -f (Get-IdText ([string]$r.OptionId)), $r.Reason) -Show }
        Write-PiLog 'What to do: check that the printer is on and the address is right, then search again.' -Show
        Write-PiLog 'Or download the driver from the manufacturer''s website and use "Install from a file".' -Show
        Exit-Pi -Code NeedsInput
    }
    Exit-Pi -Code Ok
} catch {
    Write-PiLog ('4-Decide failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'Could not work out the install plan. The details are in the run log.'
}
