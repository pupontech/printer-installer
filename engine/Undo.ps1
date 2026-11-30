# Undo.ps1 - removes what a run created (created.json), in reverse order.
#   -Attempt n : only that attempt's items, no question (used by Install-WithFallback after a failed attempt;
#                it only ever removes what this run created).
#   no -Attempt: lists everything, asks ConfirmUndo (type exactly UNDO), then removes all.
# Each removal is logged; errors do not stop the rest. Removed items are marked "Removed": true.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RunRoot,
    [int]$Attempt = -1
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Recipe.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Install.Helpers.psm1') -Force -DisableNameChecking

try {
    $RunRoot = Initialize-PiRun -RunRoot $RunRoot -Stage $(if ($Attempt -ge 0) { 'Undo attempt ' + $Attempt } else { 'Undo (whole run)' })
    $todo = @(Get-PiCreated -RunRoot $RunRoot -Attempt $Attempt | Where-Object { -not (Get-PiProp $_ 'Removed' $false) })
    if ($todo.Count -eq 0) { Exit-Pi -Code Ok -Message 'Nothing to undo.' }
    if (-not (Test-PiIsAdmin)) { Exit-Pi -Code Error -Message 'Undo must run as administrator.' }
    if ($Attempt -lt 0) {
        Write-PiLog 'This run created:' -Show
        for ($i = $todo.Count - 1; $i -ge 0; $i--) { Write-PiLog ('  {0}: {1}  (attempt {2})' -f $todo[$i].Kind, $todo[$i].Name, $todo[$i].Attempt) -Show }
        $a = Read-PiAnswer -Question 'Type UNDO to remove everything this run installed: '
        if ($a -cne 'UNDO') { Exit-Pi -Code Declined -Message 'Nothing was removed.' }
    }
    $r = Invoke-PiUndo -RunRoot $RunRoot -Attempt $Attempt
    $msg = ('Undo finished: {0} of {1} item(s) removed, {2} failed.' -f $r.Removed, $r.Total, $r.Failed)
    if ($r.Failed -gt 0) { Exit-Pi -Code Error -Message ($msg + ' See run.log; remove the rest by hand.') }
    Exit-Pi -Code Ok -Message $msg
} catch {
    Exit-Pi -Code Error -Message ('Undo failed: ' + $_.Exception.Message)
}
