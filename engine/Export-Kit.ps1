# Export-Kit.ps1 - turns a recipe into a portable, self-contained kit folder: the minimal runtime (engine\, policy.json,
# VERSION), the recipe\ folder, Install-Printer.bat (one UAC prompt, runs Apply-Recipe.ps1) and README.txt.
# Works for recipes that cannot be pushed live too (USB printers, installers with their own window).
#   -RecipeDir <dir>   the run's recipe\ folder
#   -OutDir <dir>      default: kit-<printer>-<stamp> next to the recipe folder (must be empty or new)
#   -Zip               also create <kit>.zip
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RecipeDir,
    [string]$OutDir = '',
    [switch]$Zip
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Push.Helpers.psm1') -Force -DisableNameChecking

try {
    if (-not (Test-Path -LiteralPath $RecipeDir)) { Exit-Pi -Code BadInput -Message ('The install folder was not found: ' + $RecipeDir) }
    $RecipeDir = (Resolve-Path -LiteralPath $RecipeDir).ProviderPath.TrimEnd('\')
    [void](Initialize-PiRun -RunRoot (Split-Path -Parent $RecipeDir) -Stage 'Export-Kit')
    $v = Test-PiRecipeFolder -RecipeDir $RecipeDir
    if ($null -eq $v.Recipe) { Exit-Pi -Code BadInput -Message 'The install folder does not hold a usable install description.' }
    if (-not $v.Ok) {
        foreach ($p in $v.Problems) { Write-PiLog ('  - ' + $p) -Level Error -Show }
        Exit-Pi -Code BadInput -Message 'The driver files are not intact, so no kit was made.'
    }
    $kit = New-PiKit -RecipeDir $RecipeDir -OutDir $OutDir -Zip:$Zip
    Write-PiLog ('The kit is in this folder: ' + $kit.KitDir) -Level Ok -Show
    if ($kit.ZipPath) { Write-PiLog ('The same kit as one zip file: ' + $kit.ZipPath) -Level Ok -Show }
    Write-PiLog 'On the other PC, double-click Install-Printer.bat. README.txt in the kit explains what it does and how to undo it.' -Show
    Exit-Pi -Code Ok -Message 'The kit is ready.'
} catch {
    Write-PiLog ('Export-Kit failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message ('The kit could not be made. ' + $_.Exception.Message)
}
