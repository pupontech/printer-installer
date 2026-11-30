# 4-Decide.ps1 - stage 4: pick the best install method pair. Reads device/pc/options.json + policy.json,
# writes plan.json. Changes nothing on the PC and asks nothing. The logic is in Decide.psm1 (pure function).
[CmdletBinding()]
param(
    [string]$RunRoot = '',
    [string]$Prefer = '',
    [switch]$PrintOnly
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Decide.psm1') -Force -DisableNameChecking

if (-not $RunRoot) { Exit-Pi -Code BadInput -Message '4-Decide: -RunRoot is required.' }
$RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage '4-Decide'

try {
    $device = Read-PiJson -Path (Join-Path $RunRoot 'device.json')
    $pc = Read-PiJson -Path (Join-Path $RunRoot 'pc.json')
    $options = Read-PiJson -Path (Join-Path $RunRoot 'options.json')
    if ($null -eq $device) { Exit-Pi -Code BadInput -Message 'device.json is missing or not valid. Run stage 2 first.' }
    if ($null -eq $pc) { Exit-Pi -Code BadInput -Message 'pc.json is missing or not valid. Run stage 2 first.' }
    if ($null -eq $options) { Exit-Pi -Code BadInput -Message 'options.json is missing or not valid. Run stage 3 first.' }
    $policy = Get-PiPolicy

    $plan = Get-PiInstallPlan -Device $device -Pc $pc -Options $options -Policy $policy -Prefer $Prefer -PrintOnly:$PrintOnly -CreatedAt (Get-Date -Format 's')
    Write-PiJson -Path (Join-Path $RunRoot 'plan.json') -Object $plan

    # ---- plain-English summary -------------------------------------------------------------------
    $byId = @{}
    foreach ($r in @(ConvertTo-PiArray $plan.Reasons)) { if ($r.Verdict -in 'Chosen', 'Fallback') { $byId[[string]$r.OptionId] = $r } }
    Write-Host ''
    Write-PiLog ('Plan for {0} {1}  (queue name: {2})' -f $plan.Printer.Vendor, $plan.Printer.Model, $plan.QueueName) -Level Ok -Show
    if ($plan.Print.Chosen) {
        Write-PiLog ('  Print: {0}' -f $plan.Print.Chosen) -Show
        if ($byId.ContainsKey($plan.Print.Chosen)) { Write-PiLog ('    {0}' -f $byId[$plan.Print.Chosen].Reason) -Show }
        if (@($plan.Print.Fallbacks).Count -gt 0) { Write-PiLog ('    then: {0}' -f (@($plan.Print.Fallbacks) -join ', ')) -Show }
    } else {
        Write-PiLog '  Print: nothing usable was found.' -Level Warn -Show
    }
    if ($plan.Scan.Chosen) {
        Write-PiLog ('  Scan:  {0}' -f $plan.Scan.Chosen) -Show
        if ($byId.ContainsKey($plan.Scan.Chosen)) { Write-PiLog ('    {0}' -f $byId[$plan.Scan.Chosen].Reason) -Show }
        if (@($plan.Scan.Fallbacks).Count -gt 0) { Write-PiLog ('    then: {0}' -f (@($plan.Scan.Fallbacks) -join ', ')) -Show }
    } else {
        Write-PiLog ('  Scan:  none. {0}' -f $plan.Scan.NotNeededReason) -Show
    }
    Write-PiLog ('  Attempts planned: {0}' -f @($plan.Attempts).Count) -Show
    foreach ($u in @($plan.UserInputNeeded)) { Write-PiLog ('  Needs input ({0}): {1}' -f $u.Kind, $u.Text) -Level Warn -Show }
    $ex = @(ConvertTo-PiArray $plan.Reasons | Where-Object { $_.Verdict -eq 'Excluded' -and $_.Rule })
    foreach ($e in $ex) { Write-PiLog ('  Excluded {0} ({1}): {2}' -f $e.OptionId, $e.Rule, $e.Reason) }

    if (-not $plan.Print.Chosen) { Exit-Pi -Code NeedsInput -Message 'No usable print method for this printer on this PC. plan.json was written with the reasons.' }
    Exit-Pi -Code Ok
} catch {
    Exit-Pi -Code Error -Message ('4-Decide failed: ' + $_.Exception.Message)
}
