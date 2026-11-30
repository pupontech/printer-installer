# Push-Recipe.ps1 - live push of a saved recipe to other PCs over WinRM.
#   -RecipeDir <dir>   the run's recipe\ folder (recipe.json + package files)
#   -Targets a,b       PC names or IP addresses
#   -Scan              also sweep this PC's local /24 networks for Windows PCs
# Steps: validate the recipe (pushable, package hashes) -> READY check -> list -> ApprovePush -> one credential
# (memory only) -> per READY PC: copy runtime + recipe, verify sha256 there, check-only (exit 6 = needs its own
# run), then install, one PC at a time. TrustedHosts gets only the needed addresses and is restored at the end.
# Writes push-<stamp>.json next to the recipe folder. All logic is in Push.Helpers.psm1.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RecipeDir,
    [string[]]$Targets = @(),
    [switch]$Scan
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Push.Helpers.psm1') -Force -DisableNameChecking

try {
    if (-not (Test-Path -LiteralPath $RecipeDir)) { Exit-Pi -Code BadInput -Message ('The install folder was not found: ' + $RecipeDir) }
    $RecipeDir = (Resolve-Path -LiteralPath $RecipeDir).ProviderPath.TrimEnd('\')
    [void](Initialize-PiRun -RunRoot (Split-Path -Parent $RecipeDir) -Stage 'Push-Recipe')

    $approve = { Read-PiAnswer -Question 'Push the printer to the PCs marked READY? [y/N] ' }
    $r = Invoke-PiPush -RecipeDir $RecipeDir -Targets $Targets -Scan:$Scan -ApprovePrompt $approve
    Exit-Pi -Code $r.ExitName -Message $r.Message
} catch {
    Write-PiLog ('Push-Recipe failed: ' + $_.Exception.Message) -Level Error
    Exit-Pi -Code Error -Message 'Something unexpected went wrong while sending the printer to the other PCs. The details are in the log file in the run folder.'
}
