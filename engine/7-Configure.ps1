# 7-Configure.ps1 - machine part (paper size, duplex) and user part (default printer of the SIGNED-IN user).
# DEFAULT PRINTER: always set. The technician is installing THE printer for this user, so it becomes the
# default of the user who is signed in (not of the elevated admin). Nobody signed in -> a one-time task
# sets it at the user's next sign-in (recorded as a UserTask item in created.json).
# SNMP status off is part of the port created in 6-Install. Shared queues keep the print server's defaults.
# The Configure and UserDefault steps are appended to steps-attempt-<n>.json so the recipe holds the whole install.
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
    $RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage ('7-Configure attempt ' + $Attempt)
    if (-not (Test-PiIsAdmin)) { Exit-Pi -Code Error -Message 'This step needs administrator rights. Start the installer again with "Run as administrator".' }
    $plan = Read-PiJson -Path (Join-Path $RunRoot 'plan.json')
    $device = Read-PiJson -Path (Join-Path $RunRoot 'device.json')
    if ($null -eq $plan) { Exit-Pi -Code BadInput -Message 'There is no install plan yet. Run the steps again from the start.' }
    $policy = Get-PiPolicy
    $cfg = Get-PiProp $policy 'Configure'
    $queue = Resolve-PiAttemptQueue -RunRoot $RunRoot -Attempt $Attempt -Device $device -Plan $plan
    if (-not $queue) { Exit-Pi -Code Error -Message 'Could not find the printer that was just installed.' }
    Write-PiLog ("configuring '{0}'" -f $queue)

    $new = @(
        [pscustomobject][ordered]@{ Kind = 'Configure'; Queue = $queue; PaperSize = [string](Get-PiProp $cfg 'PaperSize' ''); Duplex = [string](Get-PiProp $cfg 'Duplex' '') },
        [pscustomobject][ordered]@{ Kind = 'UserDefault'; Queue = $queue; SetDefault = $true }
    )
    $stepsFile = Join-Path $RunRoot ('steps-attempt-{0}.json' -f $Attempt)
    $doc = Read-PiJson -Path $stepsFile
    if ($null -ne $doc) {
        $kept = @(ConvertTo-PiArray (Get-PiProp $doc 'Steps') | Where-Object { @('Configure', 'UserDefault') -notcontains [string](Get-PiProp $_ 'Kind' '') })
        $out = [ordered]@{}
        foreach ($p in $doc.PSObject.Properties) { $out[$p.Name] = $p.Value }
        $out['Steps'] = @($kept) + @($new)
        $out['Queue'] = $queue
        Write-PiJson -Path $stepsFile -Object ([pscustomobject]$out)
    }
    $res = Invoke-PiRecipeSteps -Steps $new -BaseDir $RunRoot -RunRoot $RunRoot -Attempt $Attempt
    switch ($res.Status) {
        'Ok' { Exit-Pi -Code Ok -Message 'The printer is set up.' }
        'NeedsInput' { Write-PiLog ('configure stopped: ' + $res.Message); Exit-Pi -Code NeedsInput -Message 'Stopped. What was installed so far will be removed.' }
        default { Write-PiLog ('configure failed: ' + $res.Message) -Level Error; Exit-Pi -Code Error -Message 'The printer settings could not be applied.' }
    }
} catch {
    Write-PiLog ('7-Configure failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'Something unexpected went wrong while setting up the printer. The details are in the log file in the run folder.'
}
