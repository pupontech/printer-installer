# Gui.Tool.psm1 - Printer Installer: the hooks steps.json cannot express. Reads the run's own files and
# sets session variables; holds none of the tool's logic and no WPF types (kit rule, see
# .claude/skills/script-gui/references/catalog.md "Hooks").
#
#   After:Decide      reads plan.json  -> QueueName, PrintMethod/PrintReason, ScanMethod/ScanReason, Fallbacks,
#                                         InputNeeded, PlanFile  (the plan card: Install-WithFallback prints
#                                         the plan right before ApprovePlan, so that dialog shows it too)
#   After:Installed   reads state.json -> Installed = '1' only when an attempt succeeded (Report runs only then)
#   Before:PushPlan   picks the recipe folder (typed, or the newest install on this PC) and the target list
#   Before:UndoPlan   picks the run folder to undo (typed name/path, or the newest run that created something)
#   Summary           the finish panel: outcome, queue, methods and why, fallbacks, test page, scanner,
#                     reminders, undo command, run log
Set-StrictMode -Version 2.0

# Plain words for methods and printers come from the engine's own helpers (read-only import). If the engine
# folder is not next to this file (a test copy), a short generic wording is used instead.
$script:PiCommon = Join-Path (Split-Path -Parent $PSScriptRoot) 'engine\PrinterInstaller.Common.psm1'
if (Test-Path -LiteralPath $script:PiCommon -PathType Leaf) {
    try { Import-Module $script:PiCommon -DisableNameChecking -ErrorAction Stop } catch { }
}

function Get-PiGuiOptionText {
    param($Option)
    if ($null -eq $Option) { return '' }
    if (Get-Command Get-PiOptionText -ErrorAction SilentlyContinue) { return [string](Get-PiOptionText $Option) }
    return 'the selected way'
}

function Get-PiGuiPrinterText {
    param($Printer)
    if ($null -eq $Printer) { return '' }
    if (Get-Command Get-PiPrinterText -ErrorAction SilentlyContinue) { return [string](Get-PiPrinterText $Printer) }
    return ((@([string](Get-GuiProp $Printer 'Vendor' ''), [string](Get-GuiProp $Printer 'Model' '')) | Where-Object { $_ }) -join ' ')
}

function Get-PiGuiRunsBase {
    param($Session)
    $b = [string]$Session.RunRootBase
    if (-not $b) { $b = Join-Path $env:ProgramData 'RIT-PrinterInstaller\Runs' }
    return $b
}

function Get-PiGuiPlanFacts {
    # Plain-English facts from plan.json. $null when the file is missing or half written.
    param([string]$RunRoot)
    if ([string]::IsNullOrEmpty($RunRoot)) { return $null }
    $r = Read-GuiJson -Path (Join-Path $RunRoot 'plan.json')
    if (-not $r.Ok -or $null -eq $r.Data) { return $null }
    $plan = $r.Data
    $reasons = @(ConvertTo-GuiItems (Get-GuiProp $plan 'Reasons' $null))
    $options = @(ConvertTo-GuiItems (Get-GuiProp $plan 'Options' $null))
    $whyOf = {
        param([string]$Id)
        foreach ($x in $reasons) {
            if ([string](Get-GuiProp $x 'OptionId' '') -eq $Id -and [string](Get-GuiProp $x 'Verdict' '') -eq 'Chosen') { return [string](Get-GuiProp $x 'Reason' '') }
        }
        return ''
    }
    $optOf = {
        param([string]$Id)
        foreach ($o in $options) { if ([string](Get-GuiProp $o 'Id' '') -eq $Id) { return $o } }
        return $null
    }
    $print = Get-GuiProp $plan 'Print' $null
    $scan = Get-GuiProp $plan 'Scan' $null
    $pid1 = [string](Get-GuiProp $print 'Chosen' '')
    $sid1 = [string](Get-GuiProp $scan 'Chosen' '')
    $fb = @()
    foreach ($f in @(ConvertTo-GuiItems (Get-GuiProp $print 'Fallbacks' $null))) { $t = Get-PiGuiOptionText (& $optOf ([string]$f)); if ($t) { $fb += $t } }
    foreach ($f in @(ConvertTo-GuiItems (Get-GuiProp $scan 'Fallbacks' $null))) { $t = Get-PiGuiOptionText (& $optOf ([string]$f)); if ($t) { $fb += ('scanning: ' + $t) } }
    $need = @()
    foreach ($n in @(ConvertTo-GuiItems (Get-GuiProp $plan 'UserInputNeeded' $null))) { $need += [string](Get-GuiProp $n 'Text' '') }
    $scanReason = $(if ($sid1) { & $whyOf $sid1 } else { [string](Get-GuiProp $scan 'NotNeededReason' '') })
    return @{
        PrinterText = Get-PiGuiPrinterText (Get-GuiProp $plan 'Printer' $null)
        QueueName = [string](Get-GuiProp $plan 'QueueName' '')
        PrintMethod = $(if ($pid1) { Get-PiGuiOptionText (& $optOf $pid1) } else { '' })
        PrintReason = $(if ($pid1) { & $whyOf $pid1 } else { 'nothing usable was found' })
        ScanMethod = $(if ($sid1) { Get-PiGuiOptionText (& $optOf $sid1) } else { 'none' })
        ScanReason = $scanReason
        Fallbacks = $(if ($fb.Count -gt 0) { $fb -join '; ' } else { 'none' })
        InputNeeded = ($need -join '; ')
        PlanFile = (Join-Path $RunRoot 'plan.json')
    }
}

Register-GuiHook -Name 'After:Decide' -Script {
    param($Session, $Action, $ExitCode)
    $f = Get-PiGuiPlanFacts -RunRoot $Session.RunRoot
    if ($null -eq $f) { return @{ Status = 'Warn'; Message = 'The plan could not be read, so it is not summarised here.' } }
    foreach ($k in @($f.Keys)) { $Session.Vars[[string]$k] = [string]$f[$k] }
    return @{ Message = 'The plan is ready.' }
}

Register-GuiHook -Name 'After:Installed' -Script {
    param($Session, $Action, $ExitCode)
    if ($ExitCode -ne 0) { return }
    $s = Read-GuiJson -Path (Join-Path $Session.RunRoot 'state.json')
    if ($s.Ok -and $null -ne $s.Data -and [int](Get-GuiProp $s.Data 'Succeeded' -1) -ge 0) { $Session.Vars['Installed'] = '1' }
}

function Find-PiGuiRecipeDir {
    # Newest <Runs>\*\recipe that holds a recipe.json (by the file's own time).
    param([string]$Base)
    if (-not (Test-Path -LiteralPath $Base -PathType Container)) { return '' }
    $best = $null; $bestTime = [datetime]::MinValue
    foreach ($d in @(Get-ChildItem -LiteralPath $Base -Directory -ErrorAction SilentlyContinue)) {
        $j = Join-Path $d.FullName 'recipe\recipe.json'
        if (Test-Path -LiteralPath $j -PathType Leaf) {
            $t = (Get-Item -LiteralPath $j).LastWriteTime
            if ($t -gt $bestTime) { $bestTime = $t; $best = Join-Path $d.FullName 'recipe' }
        }
    }
    if ($best) { return $best }
    return ''
}

Register-GuiHook -Name 'Before:PushPlan' -Script {
    param($Session, $Action)
    $typed = [string]$Session.Answers['RecipeDir']
    $dir = ''
    if ($typed) {
        # A recipe folder, or the run folder that holds one.
        if (Test-Path -LiteralPath (Join-Path $typed 'recipe.json') -PathType Leaf) { $dir = $typed }
        elseif (Test-Path -LiteralPath (Join-Path $typed 'recipe\recipe.json') -PathType Leaf) { $dir = Join-Path $typed 'recipe' }
        else { $dir = $typed }
    } else {
        $dir = Find-PiGuiRecipeDir -Base (Get-PiGuiRunsBase $Session)
    }
    $Session.Vars['RecipeDir'] = $dir
    # Targets: one comma-joined value (powershell -File does not split lists); the script splits it again.
    $parts = @(([string]$Session.Answers['PushTargets']) -split '[,;\s]+' | Where-Object { $_ -ne '' })
    $Session.Vars['PushTargets'] = ($parts -join ',')
}

Register-GuiHook -Name 'Before:UndoPlan' -Script {
    param($Session, $Action)
    $base = Get-PiGuiRunsBase $Session
    $typed = [string]$Session.Answers['UndoRun']
    $dir = ''
    if ($typed) {
        # Same as the console launcher: a full path that holds created.json, or a folder name under Runs.
        if (Test-Path -LiteralPath (Join-Path $typed 'created.json') -PathType Leaf) { $dir = $typed }
        elseif (Test-Path -LiteralPath (Join-Path (Join-Path $base $typed) 'created.json') -PathType Leaf) { $dir = Join-Path $base $typed }
    } elseif (Test-Path -LiteralPath $base -PathType Container) {
        $bestTime = [datetime]::MinValue
        foreach ($d in @(Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue)) {
            $j = Join-Path $d.FullName 'created.json'
            if (-not (Test-Path -LiteralPath $j -PathType Leaf)) { continue }
            $c = Read-GuiJson -Path $j
            if (-not $c.Ok -or $null -eq $c.Data) { continue }
            $left = @(ConvertTo-GuiItems (Get-GuiProp $c.Data 'Items' $null) | Where-Object { -not [bool](Get-GuiProp $_ 'Removed' $false) })
            if ($left.Count -eq 0) { continue }
            $t = (Get-Item -LiteralPath $j).LastWriteTime
            if ($t -gt $bestTime) { $bestTime = $t; $dir = $d.FullName }
        }
    }
    # An unknown folder is NOT passed on (Undo.ps1 would create it): empty, so the script refuses.
    $Session.Vars['UndoRun'] = $dir
}

Register-GuiHook -Name 'Summary' -Script {
    param($Session)
    $rows = @()
    $root = [string]$Session.RunRoot
    if (-not $root) { return $rows }
    try {
        $installed = ([string]$Session.Vars['Installed'] -eq '1')
        $f = Get-PiGuiPlanFacts -RunRoot $root
        $res = Read-GuiJson -Path (Join-Path $root 'result.json')
        if ($installed) {
            $rows += @{ Label = 'Outcome'; Value = 'Installed. Everything this run created is listed in the report and can be undone.'; Tone = 'SuccessFg' }
        } elseif ($Session.Phase -eq 'PLAN') {
            if ($f) { $rows += @{ Label = 'Outcome'; Value = 'Plan only: nothing was changed on this PC.'; Tone = 'SuccessFg' } }
        } elseif ($f) {
            $rows += @{ Label = 'Outcome'; Value = 'Nothing was installed on this PC by this run (declined, stopped, or every way failed and was undone).'; Tone = 'WarningFg' }
        }
        if ($f) {
            if ($f.PrinterText) { $rows += @{ Label = 'Printer'; Value = $f.PrinterText } }
            $rows += @{ Label = 'Name on this PC'; Value = $f.QueueName }
            $rows += @{ Label = 'How it prints'; Value = $(if ($f.PrintMethod) { $f.PrintMethod } else { 'no usable way was found' }) }
            $rows += @{ Label = 'How it scans'; Value = $(if ($f.ScanMethod -eq 'none') { 'no scanner is set up' + $(if ($f.ScanReason) { ' - ' + $f.ScanReason } else { '' }) } else { $f.ScanMethod }) }
            $rows += @{ Label = 'If that fails'; Value = $f.Fallbacks }
            if ($f.InputNeeded) { $rows += @{ Label = 'You may be asked'; Value = $f.InputNeeded; Tone = 'WarningFg' } }
        }
        if ($installed -and $res.Ok -and $null -ne $res.Data) {
            $d = $res.Data
            $tp = [string](Get-GuiProp $d 'TestPage' '')
            $tpText = switch ($tp) { 'Printed' { 'printed' } 'Failed' { 'did not print' } 'Skipped' { 'not sent (skipped)' } default { $tp } }
            $rows += @{ Label = 'Test page'; Value = $tpText; Tone = $(if ($tp -eq 'Failed') { 'WarningFg' } else { 'Foreground' }) }
            $sl = Get-GuiProp $d 'ScannerListed' $null
            if ($null -ne $sl) { $rows += @{ Label = 'Scanner'; Value = $(if ([bool]$sl) { 'Windows lists it' } else { 'Windows does not list it yet - the scan driver may need its own run' }); Tone = $(if ([bool]$sl) { 'Foreground' } else { 'WarningFg' }) } }
            $rows += @{ Label = 'Other PCs'; Value = $(if ([bool](Get-GuiProp $d 'Pushable' $false)) { 'this install can be copied to other PCs with "Push a finished install to other PCs"' } else { 'cannot be copied to other PCs directly. ' + [string](Get-GuiProp $d 'PushNotes' '') }) }
            foreach ($m in @(ConvertTo-GuiItems (Get-GuiProp $d 'Reminders' $null))) { $rows += @{ Label = 'Reminder'; Value = [string]$m; Tone = 'WarningFg' } }
            $rows += @{ Label = 'To undo'; Value = 'use "Undo a run" in this window' }
        }
        $log = Join-Path $root 'run.log'
        if (Test-Path -LiteralPath $log -PathType Leaf) { $rows += @{ Label = 'Log of this run'; Value = $log; Path = $log } }
    } catch {
        $rows += @{ Label = 'Summary'; Value = 'The summary could not be built.'; Tone = 'WarningFg' }
    }
    return $rows
}
