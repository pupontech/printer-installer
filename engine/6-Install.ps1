# 6-Install.ps1 - changes this PC for one attempt: driver, port, queue (or connection / vendor installer),
# scan driver. Builds the step list (Install.Helpers.psm1: New-PiInstallSteps), saves it as
# steps-attempt-<n>.json, then runs it with Invoke-PiRecipeSteps. Records everything it creates in created.json.
# NEVER creates a WSD port. Contract: ..\CONTRACTS.md
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RunRoot,
    [Parameter(Mandatory = $true)][int]$Attempt
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Recipe.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Install.Helpers.psm1') -Force -DisableNameChecking

try {
    $RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage ('6-Install attempt ' + $Attempt)
    if (-not (Test-PiIsAdmin)) { Exit-Pi -Code Error -Message 'This step must run as administrator.' }
    $plan = Read-PiJson -Path (Join-Path $RunRoot 'plan.json')
    $device = Read-PiJson -Path (Join-Path $RunRoot 'device.json')
    $pc = Read-PiJson -Path (Join-Path $RunRoot 'pc.json')
    $get = Read-PiJson -Path (Join-Path $RunRoot ('get-attempt-{0}.json' -f $Attempt))
    if ($null -eq $plan -or $null -eq $device -or $null -eq $pc) { Exit-Pi -Code BadInput -Message 'plan.json, device.json or pc.json is missing' }
    if ($null -eq $get -or -not [bool](Get-PiProp $get 'Ok' $false)) { Exit-Pi -Code BadInput -Message ('get-attempt-{0}.json is missing or not Ok' -f $Attempt) }

    # Existing queue for this printer? (ask once per run; later attempts reuse the answer)
    $dec = Resolve-PiQueueDecision -RunRoot $RunRoot -Attempt $Attempt -Plan $plan -Device $device -Pc $pc
    if ($dec.Status -eq 'NeedsInput') { Exit-Pi -Code NeedsInput -Message 'Stopped at the existing-printer question.' }
    Write-PiLog ("queue name: {0} (existing printer decision: {1})" -f $dec.QueueName, $dec.Decision) -Show

    $built = New-PiInstallSteps -Plan $plan -Attempt $Attempt -Get $get -Device $device -Pc $pc -QueueName $dec.QueueName
    foreach ($n in @($built.Notes)) { Write-PiLog $n -Show }
    $doc = [pscustomobject][ordered]@{
        SchemaVersion = 1; ToolVersion = (Get-PiVersion); CreatedOn = [string](Get-PiProp $pc 'ComputerName' $env:COMPUTERNAME)
        CreatedAt = (Get-Date -Format 's'); Attempt = $Attempt; Queue = $built.Queue
        Printer = (Get-PiProp $plan 'Printer'); Requirements = $built.Requirements; Steps = @($built.Steps)
    }
    $stepsFile = Join-Path $RunRoot ('steps-attempt-{0}.json' -f $Attempt)
    Write-PiJson -Path $stepsFile -Object $doc

    $res = Invoke-PiRecipeSteps -Steps $built.Steps -BaseDir $RunRoot -RunRoot $RunRoot -Attempt $Attempt
    switch ($res.Status) {
        'Ok' { Exit-Pi -Code Ok -Message 'Install steps finished.' }
        'NeedsInput' { Exit-Pi -Code NeedsInput -Message ('Stopped: ' + $res.Message) }
        default { Exit-Pi -Code Error -Message ('Install failed: ' + $res.Message) }
    }
} catch {
    Exit-Pi -Code Error -Message ('6-Install failed: ' + $_.Exception.Message)
}
