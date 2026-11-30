# Apply-Recipe.ps1 - runs a saved recipe (recipe\recipe.json + package files) on THIS PC: push target or
# portable kit. First checks the recipe fits (architecture, protected print mode, printer reachable, package
# sha256); a mismatch prints why and exits DoesNotFit with nothing changed. -CheckOnly stops after the check.
# The run gets its own folder under -LogDir (<PC>-applied-<stamp>) so Undo.ps1 works there too.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RecipeDir,
    [switch]$CheckOnly,
    [string]$LogDir = ''
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Recipe.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Install.Helpers.psm1') -Force -DisableNameChecking

try {
    if (-not $LogDir) { $LogDir = Join-Path $env:ProgramData 'RIT-PrinterInstaller\Runs' }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $run = Join-Path $LogDir ('{0}-applied-{1}' -f $env:COMPUTERNAME, $stamp)
    $run = Initialize-PiRun -RunRoot $run -Stage 'Apply-Recipe'
    if (-not (Test-Path -LiteralPath $RecipeDir)) { Exit-Pi -Code BadInput -Message ('RecipeDir not found: ' + $RecipeDir) }
    $RecipeDir = (Resolve-Path -LiteralPath $RecipeDir).ProviderPath
    $recipe = Read-PiJson -Path (Join-Path $RecipeDir 'recipe.json')
    if ($null -eq $recipe) { Exit-Pi -Code BadInput -Message 'recipe.json is missing or not valid' }

    $pr = Get-PiProp $recipe 'Printer'
    Write-PiLog ('Recipe: {0} {1} (made on {2})' -f (Get-PiProp $pr 'Vendor' ''), (Get-PiProp $pr 'Model' ''), (Get-PiProp $recipe 'CreatedOn' '')) -Show
    $fit = Test-PiRecipeFits -RecipeDir $RecipeDir -Recipe $recipe
    if (-not $fit.Fits) {
        Write-PiLog 'This recipe does not fit this PC:' -Level Warn -Show
        foreach ($p in $fit.Problems) { Write-PiLog ('  - ' + $p) -Level Warn -Show }
        Exit-Pi -Code DoesNotFit -Message 'Needs its own run (nothing was changed).'
    }
    Write-PiLog 'The recipe fits this PC.' -Level Ok -Show
    if ($CheckOnly) { Exit-Pi -Code Ok -Message 'Check only; nothing was changed.' }

    if (-not (Test-PiIsAdmin)) { Exit-Pi -Code Error -Message 'Apply-Recipe must run as administrator.' }
    $a = Read-PiAnswer -Question 'Install the printer from this recipe? [y/N] '
    if ($a -ine 'y') { Exit-Pi -Code Declined -Message 'Not approved; nothing was changed.' }

    $res = Invoke-PiRecipeSteps -Steps (Get-PiProp $recipe 'Steps') -BaseDir $RecipeDir -RunRoot $run -Attempt 0
    Write-PiLog ('Run folder (Undo.ps1 -RunRoot works here): ' + $run) -Show
    switch ($res.Status) {
        'Ok' { Exit-Pi -Code Ok -Message 'Recipe applied.' }
        'NeedsInput' { Exit-Pi -Code NeedsInput -Message ('Stopped: ' + $res.Message) }
        default {
            Write-PiLog 'Part of the install may be in place. Run Undo.ps1 on the run folder above to remove it.' -Level Warn -Show
            Exit-Pi -Code Error -Message ('Recipe failed: ' + $res.Message)
        }
    }
} catch {
    Exit-Pi -Code Error -Message ('Apply-Recipe failed: ' + $_.Exception.Message)
}
