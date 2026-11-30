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
    if (-not (Test-Path -LiteralPath $RecipeDir)) { Exit-Pi -Code BadInput -Message ('The install folder was not found: ' + $RecipeDir) }
    $RecipeDir = (Resolve-Path -LiteralPath $RecipeDir).ProviderPath
    $recipe = Read-PiJson -Path (Join-Path $RecipeDir 'recipe.json')
    if ($null -eq $recipe) { Exit-Pi -Code BadInput -Message 'The install folder does not hold a usable install description.' }

    $pr = Get-PiProp $recipe 'Printer'
    Write-PiLog ('Printer: {0} (set up before on {1})' -f (Get-PiPrinterText $pr), (Get-PiProp $recipe 'CreatedOn' 'another PC')) -Show
    $fit = Test-PiRecipeFits -RecipeDir $RecipeDir -Recipe $recipe
    if (-not $fit.Fits) {
        Write-PiLog 'This install cannot be used on this PC as it is:' -Level Warn -Show
        foreach ($p in $fit.Problems) { Write-PiLog ('  - ' + $p) -Level Warn -Show }
        Exit-Pi -Code DoesNotFit -Message 'This PC needs its own run of the installer. Nothing was changed.'
    }
    Write-PiLog 'This install fits this PC.' -Level Ok -Show
    if ($CheckOnly) { Exit-Pi -Code Ok -Message 'Check done. Nothing was changed.' }

    if (-not (Test-PiIsAdmin)) { Exit-Pi -Code Error -Message 'This needs administrator rights. Start it again with "Run as administrator".' }
    $a = Read-PiAnswer -Question 'Install the printer from this recipe? [y/N] '
    if ($a -ine 'y') { Exit-Pi -Code Declined -Message 'Not approved. Nothing was changed on this PC.' }

    $res = Invoke-PiRecipeSteps -Steps (Get-PiProp $recipe 'Steps') -BaseDir $RecipeDir -RunRoot $run -Attempt 0
    Write-PiLog ('Install log folder (needed to undo this install later): ' + $run) -Show
    switch ($res.Status) {
        'Ok' { Exit-Pi -Code Ok -Message 'The printer is installed.' }
        'NeedsInput' { Write-PiLog ('stopped: ' + $res.Message); Exit-Pi -Code NeedsInput -Message 'Stopped. Part of the install may still be on this PC.' }
        default {
            Write-PiLog 'Part of the install may still be on this PC. Use the Undo option on the folder above to remove it.' -Level Warn -Show
            Write-PiLog ('recipe failed: ' + $res.Message) -Level Error
            Exit-Pi -Code Error -Message 'The printer could not be installed.'
        }
    }
} catch {
    Write-PiLog ('Apply-Recipe failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'Something unexpected went wrong while installing the printer. The details are in the log file in the run folder.'
}
