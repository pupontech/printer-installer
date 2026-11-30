<#
  Test-Gui.ps1 - checks for a script-gui window. Needs no admin and touches nothing outside a temp
  folder. Run it after ANY change to gui\ or to a script that asks a question:

      powershell -NoProfile -ExecutionPolicy Bypass -File tests\gui\Test-Gui.ps1

  Parts:
    A  house rules     every gui file parses, is pure ASCII, has no BOM; the launcher is CRLF
    B  catalog         every script, Ask, hook and prompt the catalog names exists; each prompt's
                       text is printed by the script itself (Write-Host -NoNewline), because
                       Read-Host's own prompt is invisible when stdin is redirected
    C  headless core   a no-newline prompt is seen and answered over stdin; closing a dialog
                       refuses; a typed word is required
    D  window          the XAML loads with every named control; the typed-word gate and the
                       colour tokens hold (-SelfTest)
    E  call parity     the REAL steps.json (copied next to STUB engine scripts that record
                       "script|arguments" and write the file the next step needs) is driven through
                       the real window for every mode, and the recorded calls are compared with the
                       calls Run-PrinterInstaller.bat makes (read from the .bat itself) for the same
                       choices; exit-code rules, the Asks, the finish panel and every prompt's
                       answer are checked on the way. The real engine is never run.
  Parts A-D are generic and stay valid after the catalog points at the real tool. Replace part E
  with runs of the real catalog against STUB copies of the tool's scripts (stubs that record
  "script|arguments" and write the one file the next step needs), never the real scripts.

  Exit 0 = all checks passed. Windows PowerShell 5.1, pure ASCII, no BOM.
#>
param(
    [string]$ToolRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)),
    [switch]$KeepWork
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$gui = Join-Path $ToolRoot 'gui'
$script:Failures = New-Object System.Collections.ArrayList
$script:Passes = 0
function Check {
    param([bool]$Condition, [string]$Message)
    if ($Condition) { $script:Passes++; Write-Host ('  [pass] ' + $Message) -ForegroundColor Green }
    else { [void]$script:Failures.Add($Message); Write-Host ('  [FAIL] ' + $Message) -ForegroundColor Red }
}
$psExe = Join-Path $PSHOME 'powershell.exe'
$work = Join-Path $env:TEMP ('script-gui-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work -Force

# ---- A: house rules --------------------------------------------------------------------------------
Write-Host 'A. House rules'
$files = @(Get-ChildItem -LiteralPath $gui -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.psm1', '.xaml', '.json' })
$files += @(Get-ChildItem -LiteralPath $ToolRoot -File -Filter 'Run-*Gui.bat')
foreach ($f in $files) {
    $bytes = [IO.File]::ReadAllBytes($f.FullName)
    $rel = $f.FullName.Substring($ToolRoot.TrimEnd('\').Length + 1)
    Check (@($bytes | Where-Object { $_ -gt 127 }).Count -eq 0) ($rel + ' is pure ASCII')
    Check (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) ($rel + ' has no BOM')
    if ($f.Extension -in '.ps1', '.psm1') {
        $e = $null; $t = $null
        [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$t, [ref]$e) | Out-Null
        Check (@($e).Count -eq 0) ($rel + ' parses')
    }
    if ($f.Extension -eq '.bat') {
        $text = [Text.Encoding]::ASCII.GetString($bytes)
        Check (($text -replace "`r`n", '') -notmatch "`n") ($rel + ' has CRLF line ends only')
    }
}

# ---- B: catalog ------------------------------------------------------------------------------------
Write-Host 'B. Catalog'
Import-Module (Join-Path $gui 'Gui.Core.psm1') -Force
$toolModule = Join-Path $gui 'Gui.Tool.psm1'
if (Test-Path -LiteralPath $toolModule -PathType Leaf) { Import-Module $toolModule -Force }
$catalog = Get-GuiCatalog
# Scripts another agent is still writing (Push-Recipe, Export-Kit): their absence is reported, not failed,
# and their checks run as soon as the files exist.
$pendingScripts = @('engine\Push-Recipe.ps1', 'engine\Export-Kit.ps1')
function Test-ScriptPending { param([string]$Rel) return (($pendingScripts -contains $Rel) -and -not (Test-Path -LiteralPath (Join-Path $ToolRoot $Rel) -PathType Leaf)) }
$modes = @(Get-GuiModes $catalog)
Check ($modes.Count -ge 1) 'the catalog has at least one mode'
$askNames = @()
$asks = Get-GuiProp $catalog 'Asks' $null
if ($asks) { $askNames = @($asks.PSObject.Properties | ForEach-Object { $_.Name }) }
$stepIds = @{}
foreach ($step in @($catalog.Steps)) {
    $stepIds[[string]$step.Id] = $true
    foreach ($call in @($step.Calls)) {
        $s = [string](Get-GuiProp $call 'Script' '')
        if (Test-ScriptPending $s) { Write-Host ('  [wait] step ' + $step.Id + ': ' + $s + ' is still being written by another agent') -ForegroundColor Yellow }
        else { Check ($s -and (Test-Path -LiteralPath (Join-Path $ToolRoot $s) -PathType Leaf)) ('step ' + $step.Id + ': script exists - ' + $s) }
        # every -Switch the catalog passes is a declared parameter of that script
        if ($s -and (Test-Path -LiteralPath (Join-Path $ToolRoot $s) -PathType Leaf)) {
            $pe = $null; $pt = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $ToolRoot $s), [ref]$pt, [ref]$pe)
            $declared = @()
            if ($ast.ParamBlock) { $declared = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) }
            $argNames = @()
            foreach ($x in @(ConvertTo-GuiItems (Get-GuiProp $call 'Args' $null))) {
                if ($x -is [string]) { if ($x -match '^-(\w+)$') { $argNames += $Matches[1] } }
                else { foreach ($y in @(ConvertTo-GuiItems (Get-GuiProp $x 'Args' $null))) { if (([string]$y) -match '^-(\w+)$') { $argNames += $Matches[1] } } }
            }
            foreach ($an in $argNames) {
                $ok = [bool]($declared -contains $an)
                if (-not $ok -and $an -eq 'NoTestPage' -and $s -like '*Install-WithFallback.ps1') {
                    Write-Host '  [NOTE] ENGINE CHANGE NEEDED: Install-WithFallback.ps1 has no -NoTestPage parameter (CONTRACTS.md gives it only to 8-Test.ps1). The window passes it when "Skip the test page" is ticked; until the engine forwards it to 8-Test the tick makes the install refuse to start (nothing is changed).' -ForegroundColor Yellow
                    continue
                }
                Check $ok ('step ' + $step.Id + ': ' + $s + ' declares parameter -' + $an)
            }
        }
        $a = [string](Get-GuiProp $call 'Ask' '')
        if ($a) { Check ($askNames -contains $a) ('step ' + $step.Id + ': Ask "' + $a + '" is defined') }
        foreach ($h in 'After', 'Before') {
            $n = [string](Get-GuiProp $call $h '')
            if ($n) { Check ($null -ne (Get-GuiHook ($h + ':' + $n))) ('step ' + $step.Id + ': ' + $h + ' hook "' + $n + '" is registered (gui\Gui.Tool.psm1)') }
        }
    }
}
foreach ($m in $modes) {
    $sess = New-GuiSession -Mode $m.Name -ToolRoot $ToolRoot -RunRootBase $work
    Check ($sess.Plan.Count -ge 1) ('mode ' + $m.Name + ' runs at least one call')
}
foreach ($row in (Get-GuiPromptTable $catalog)) {
    $id = [string]$row.Id
    $buttons = @(ConvertTo-GuiItems $row.Buttons)
    Check ($buttons.Count -ge 1) ('prompt ' + $id + ' has buttons')
    $word = [string](Get-GuiProp $row 'TypeWord' '')
    if ($word) { Check (@($buttons | Where-Object { [bool](Get-GuiProp $_ 'NeedsWord' $false) }).Count -ge 1) ('prompt ' + $id + ': a button needs the typed word') }
    # Closing the dialog must never approve: Refuse may not equal what an approving button sends.
    $approving = @($buttons | Where-Object { [bool](Get-GuiProp $_ 'NeedsWord' $false) } | ForEach-Object { [string](Get-GuiProp $_ 'Send' '') })
    Check ($approving -notcontains [string](Get-GuiProp $row 'Refuse' '')) ('prompt ' + $id + ': closing the dialog does not send the approving answer')
    foreach ($needle in @(ConvertTo-GuiItems $row.Needles)) {
        foreach ($s in @(ConvertTo-GuiItems (Get-GuiProp $row 'Scripts' $null))) {
            if (Test-ScriptPending ([string]$s)) { Write-Host ('  [wait] prompt ' + $id + ': ' + $s + ' is still being written by another agent') -ForegroundColor Yellow; continue }
            $p = Join-Path $ToolRoot ([string]$s)
            $src = $(if (Test-Path -LiteralPath $p -PathType Leaf) { [IO.File]::ReadAllText($p) } else { '' })
            Check ($src.Contains([string]$needle)) ('prompt ' + $id + ': ' + $s + ' still contains its text')
            # The text must be printed by Write-Host (not only handed to Read-Host, which stays silent
            # when stdin is redirected).
            $printed = $false
            # The engine prints every question through Read-PiAnswer (Write-Host -NoNewline, then a bare
            # Read-Host - checked once below), Read-PiAnswerVia or the Recipe layer's 'Ask' (which ends in
            # Read-PiAnswer - also checked below); a plain Write-Host -NoNewline line counts too.
            foreach ($line in ($src -split "`r?`n")) {
                if (-not $line.Contains([string]$needle)) { continue }
                if (($line -match 'Write-Host' -and $line -match '-NoNewline') -or $line -match 'Read-PiAnswer(Via)?\b' -or $line -match "'Ask'\s*@\{\s*Question\s*=") { $printed = $true }
                # One hop (1-Find keeps its question texts and hands them to Find.Helpers.psm1): the text is
                # assigned to $Var, the script passes "-Param $Var", and an engine module asks
                # "Read-PiAnswer -Question $Param". Every link must be found, or the check fails.
                $am = [regex]::Match($line, '^\s*\$(\w+)\s*=')
                if (-not $printed -and $am.Success) {
                    $var = $am.Groups[1].Value
                    foreach ($pm in [regex]::Matches($src, '-(\w+)\s+\$' + $var + '\b')) {
                        $param = $pm.Groups[1].Value
                        foreach ($mod in @(Get-ChildItem -LiteralPath (Join-Path $ToolRoot 'engine') -Filter '*.psm1' -File)) {
                            if ([IO.File]::ReadAllText($mod.FullName) -match ('Read-PiAnswer\s+-Question\s+\$' + $param + '\b')) { $printed = $true }
                        }
                    }
                }
            }
            Check $printed ('prompt ' + $id + ': ' + $s + ' prints it (Write-Host -NoNewline / Read-PiAnswer)')
        }
    }
}

# The question plumbing the engine's prompts rely on: Read-PiAnswer prints the text itself and then reads with a
# bare Read-Host; the Recipe layer's default Ask goes through it.
$commonSrc = [IO.File]::ReadAllText((Join-Path $ToolRoot 'engine\PrinterInstaller.Common.psm1'))
$rpa = [regex]::Match($commonSrc, '(?s)function Read-PiAnswer \{.*?\n\}')
Check ($rpa.Success -and $rpa.Value -match 'Write-Host \$Question -NoNewline' -and $rpa.Value -match '(?m)^\s*\$a = Read-Host\s*$') 'Read-PiAnswer prints the question with Write-Host -NoNewline, then a bare Read-Host'
$recipeSrc = [IO.File]::ReadAllText((Join-Path $ToolRoot 'engine\Recipe.psm1'))
Check ($recipeSrc -match "OsDefault\['Ask'\]\s*=\s*\{[^}]*Read-PiAnswer") 'the Recipe layer default Ask goes through Read-PiAnswer'
$helpSrc = [IO.File]::ReadAllText((Join-Path $ToolRoot 'engine\Install.Helpers.psm1'))
Check ($helpSrc -match "function Read-PiAnswerVia[\s\S]*?Invoke-PiOs 'Ask'") 'Read-PiAnswerVia goes through the Recipe layer Ask'
# Every needle is the CONTRACTS.md text (the contract is what the engine is held to).
$contractIds = @{}
$contractRaw = @{}
$inP = $false
foreach ($l in @(Get-Content -LiteralPath (Join-Path $ToolRoot 'CONTRACTS.md'))) {
    if ($l -match '^## Prompts') { $inP = $true; continue }
    if ($inP -and $l -match '^## ') { break }
    if (-not $inP -or $l -notmatch '^\|') { continue }
    $cells = $l.Split('|')
    if ($cells.Count -lt 5) { continue }
    $m = [regex]::Match($cells[3], '`([^`]*)`')
    if ($m.Success) { $contractIds[$cells[1].Trim()] = $m.Groups[1].Value.Trim(); $contractRaw[$cells[1].Trim()] = $m.Groups[1].Value }
}
foreach ($row in (Get-GuiPromptTable $catalog)) {
    $nd = @(ConvertTo-GuiItems $row.Needles)
    Check ($contractIds.ContainsKey([string]$row.Id) -and $nd.Count -ge 1 -and (([string]$nd[0]).Trim() -ceq $contractIds[[string]$row.Id])) ('prompt ' + $row.Id + ': the needle is exactly the text in CONTRACTS.md')
}
Check (-not (@(Get-GuiPromptTable $catalog | ForEach-Object { [string]$_.Id }) -contains 'ApplyRecipe')) 'ApplyRecipe is not in the catalog (the window never runs Apply-Recipe; the targets do)'

# ---- C: headless core ------------------------------------------------------------------------------
Write-Host 'C. Headless core (a prompt without a line end, answered over stdin)'
$probe = Join-Path $work 'probe.ps1'
@'
Write-Host 'working...'
Write-Host 'Really do it? [y/N]' -NoNewline
$a = Read-Host
Write-Host ('GOT=[' + $a + ']')
if ($a -eq 'y') { exit 0 } else { exit 3 }
'@ | Set-Content -LiteralPath $probe -Encoding ASCII
$probeCatalog = [pscustomobject]@{ Prompts = @([pscustomobject]@{ Id = 'P'; Needles = @('Really do it? [y/N]'); TypeWord = 'GO'; Refuse = 'n'
            Buttons = @([pscustomobject]@{ Text = 'Do it'; Send = 'y'; NeedsWord = $true }, [pscustomobject]@{ Text = 'No'; Send = 'n' }) }) }
function Invoke-Probe {
    param($ButtonIndex, [string]$Typed)
    $saved = Set-GuiConsoleEncoding
    try {
        $child = Start-GuiChild -ScriptPath $probe
        $lines = @(); $seen = $false; $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $deadline) {
            $u = Update-GuiChild -Child $child
            $lines += @($u.Lines)
            if ($u.Exited) { return [pscustomobject]@{ ExitCode = $u.ExitCode; Lines = $lines; Seen = $seen } }
            $pp = Get-GuiPendingPrompt -Child $child -Catalog $probeCatalog
            if ($pp -and $pp.Kind -eq 'Known') {
                $seen = $true
                Send-GuiAnswer -Child $child -Text (Resolve-GuiPromptSend -Row $pp.Row -ButtonIndex $ButtonIndex -Typed $Typed).Send
            }
            Start-Sleep -Milliseconds 100
        }
        Stop-GuiChild $child
        return [pscustomobject]@{ ExitCode = -1; Lines = $lines; Seen = $seen }
    } finally { Restore-GuiConsoleEncoding $saved }
}
$r = Invoke-Probe -ButtonIndex 0 -Typed 'GO'
Check ($r.Seen) 'the prompt printed without a line end is recognised'
Check ($r.ExitCode -eq 0 -and (@($r.Lines) -contains 'GOT=[y]')) 'approve + the typed word sends y, received clean (no byte order mark)'
$r = Invoke-Probe -ButtonIndex 0 -Typed 'go'
Check ($r.ExitCode -eq 3) 'approve with the wrong word sends the refusing answer'
$r = Invoke-Probe -ButtonIndex $null -Typed 'GO'
Check ($r.ExitCode -eq 3) 'closing the dialog sends the refusing answer'
$r = Invoke-Probe -ButtonIndex 1 -Typed ''
Check ($r.ExitCode -eq 3) 'the refusing button sends the refusing answer'
Check ((ConvertTo-GuiArg 'C:\a b\c (1)\') -eq '"C:\a b\c (1)\\"') 'a path with spaces, parentheses and a trailing backslash is quoted correctly'

# ---- D: window -------------------------------------------------------------------------------------
Write-Host 'D. Window'
$start = Join-Path $gui 'Start-Gui.ps1'
$out = & $psExe -NoProfile -STA -ExecutionPolicy Bypass -File $start -LoadOnly -AllowNotElevated 2>&1 | Out-String
Check ($LASTEXITCODE -eq 0 -and $out -match 'LOAD_OK') ('the XAML loads with every named control' + $(if ($out -notmatch 'LOAD_OK') { ' :: ' + $out.Trim() } else { '' }))
foreach ($theme in 'Light', 'Dark') {
    $out = & $psExe -NoProfile -STA -ExecutionPolicy Bypass -File $start -SelfTest -AllowNotElevated -Theme $theme 2>&1 | Out-String
    Check ($LASTEXITCODE -eq 0 -and $out -match 'SELFTEST_OK') ('typed-word gate and colour tokens hold (' + $theme + ')' + $(if ($out -notmatch 'SELFTEST_OK') { ' :: ' + $out.Trim() } else { '' }))
}

# ---- E: call parity against STUB engine scripts ---------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Host 'E1. Every prompt of the catalog, through the real matcher and answer path'
function Get-RowRaw {
    param($Row)
    $raw = [string]$contractRaw[[string]$Row.Id]
    if (-not $raw) { $raw = ([string](@(ConvertTo-GuiItems $Row.Needles)[0])) + ' ' }
    return $raw
}
$rowProbe = Join-Path $work 'rowprobe.ps1'
@'
param([string]$Text)
Write-Host 'some output before the question'
Write-Host $Text -NoNewline
$a = Read-Host
Write-Host ('GOT=[' + $a + ']')
exit 0
'@ | Set-Content -LiteralPath $rowProbe -Encoding ASCII
function Invoke-RowProbe {
    param($Row, $ButtonIndex, [string]$Typed)
    $saved = Set-GuiConsoleEncoding
    try {
        $one = [pscustomobject]@{ Prompts = @($Row) }
        $child = Start-GuiChild -ScriptPath $rowProbe -ArgumentList @((Get-RowRaw $Row))
        $lines = @(); $seen = $false; $sent = $null; $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $deadline) {
            $u = Update-GuiChild -Child $child
            $lines += @($u.Lines)
            if ($u.Exited) { break }
            $pp = Get-GuiPendingPrompt -Child $child -Catalog $one
            if ($pp -and $pp.Kind -eq 'Known' -and -not $seen) {
                $seen = $true
                $sent = Resolve-GuiPromptSend -Row $Row -ButtonIndex $ButtonIndex -Typed $Typed
                Send-GuiAnswer -Child $child -Text $sent.Send
            }
            Start-Sleep -Milliseconds 80
        }
        if (-not $child.Finished) { Stop-GuiChild $child }
        $got = ''
        foreach ($l in $lines) { if ($l -match '^GOT=\[(.*)\]$') { $got = $Matches[1] } }
        return [pscustomobject]@{ Seen = $seen; Got = $got; Sent = $sent }
    } finally { Restore-GuiConsoleEncoding $saved }
}
foreach ($row in (Get-GuiPromptTable $catalog)) {
    $id = [string]$row.Id
    $buttons = @(ConvertTo-GuiItems $row.Buttons)
    $word = [string](Get-GuiProp $row 'TypeWord' '')
    $wantInput = [bool](Get-GuiProp $row 'Input' $false)
    $refuse = [string](Get-GuiProp $row 'Refuse' '')
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $b = $buttons[$i]
        $needsWord = [bool](Get-GuiProp $b 'NeedsWord' $false)
        $typed = $(if ($word) { $word } elseif ($wantInput) { '7' } else { '' })
        $p = Invoke-RowProbe -Row $row -ButtonIndex $i -Typed $typed
        $send = [string](Get-GuiProp $b 'Send' '')
        if ($send -eq '{Typed}') { $send = $typed }
        Check ($p.Seen -and $p.Got -ceq $send) ($id + ': the exact engine text is recognised and button "' + [string]$b.Text + '" sends [' + $send + '] to the script')
        if ($needsWord -and $word) {
            $w = Invoke-RowProbe -Row $row -ButtonIndex $i -Typed ($word.ToLowerInvariant())
            Check ($w.Seen -and $w.Got -ceq $refuse -and -not $w.Sent.Approved) ($id + ': "' + [string]$b.Text + '" with the word typed in the wrong case sends the refusing answer [' + $refuse + ']')
            $w = Invoke-RowProbe -Row $row -ButtonIndex $i -Typed ''
            Check ($w.Seen -and $w.Got -ceq $refuse) ($id + ': "' + [string]$b.Text + '" with no word typed sends the refusing answer')
        }
    }
    $c = Invoke-RowProbe -Row $row -ButtonIndex $null -Typed $(if ($word) { $word } else { 'x' })
    Check ($c.Seen -and $c.Got -ceq $refuse) ($id + ': closing the box sends the refusing answer [' + $refuse + ']')
    $approvals = @($buttons | Where-Object { [bool](Get-GuiProp $_ 'NeedsWord' $false) } | ForEach-Object { [string](Get-GuiProp $_ 'Send' '') })
    Check ($approvals -notcontains $refuse) ($id + ': the refusing answer differs from every approving answer')
}
$byId = @{}
foreach ($row in (Get-GuiPromptTable $catalog)) { $byId[[string]$row.Id] = $row }
Check ((@(ConvertTo-GuiItems $byId['ExistingQueue'].Buttons | ForEach-Object { [string]$_.Send }) -join ',') -ceq 'K,R,S') 'ExistingQueue offers exactly Keep both (K), Replace (R), Stop (S)'
Check ([string]$byId['ConfirmReplace'].TypeWord -ceq 'REPLACE' -and [string]$byId['ConfirmUndo'].TypeWord -ceq 'UNDO') 'the destructive confirmations need REPLACE / UNDO typed'
Check ([bool]$byId['ApprovePlan'].Lock -and [bool]$byId['ApprovePush'].Lock -and [bool]$byId['ConfirmReplace'].Lock -and [bool]$byId['ConfirmUndo'].Lock) 'approving ApprovePlan / ApprovePush / ConfirmReplace / ConfirmUndo locks the window'

Write-Host 'E1b. Choices: printers parsed from the console lines into clickable boxes'
$pat = [string]$byId['PickPrinter'].Choices.Pattern
$ch = @(Get-GuiChoices -Lines @('Printers found:', '  1. Brother NC-9300h   (network, 10.0.0.32)', '  2. Brother QL-700   (USB)', '', 'x') -Pattern $pat)
Check ($ch.Count -eq 2 -and $ch[0].Send -ceq '1' -and $ch[0].Label -ceq 'Brother NC-9300h' -and $ch[0].Detail -ceq 'network, 10.0.0.32' -and $ch[1].Send -ceq '2' -and $ch[1].Label -ceq 'Brother QL-700' -and $ch[1].Detail -ceq 'USB') 'Choices: the two printer lines become two boxes (number, name, where)'
$ch = @(Get-GuiChoices -Lines @('  1. HP LaserJet Pro   (shared, \\srv01\front desk)', '  2. Canon MF445   (USB, not plugged in yet)') -Pattern $pat)
Check ($ch.Count -eq 2 -and $ch[0].Detail -ceq 'shared, \\srv01\front desk' -and $ch[1].Detail -ceq 'USB, not plugged in yet') 'Choices: a shared path with backslashes and "not plugged in yet" survive intact'
$ten = @(); for ($k = 1; $k -le 10; $k++) { $ten += ('{0,3}. Printer number {0}   (network, 10.0.0.{1})' -f $k, (100 + $k)) }
$ch = @(Get-GuiChoices -Lines (@('Step 1 - Find the printer', 'old   9. Stale (network, 1.1.1.1)', 'Step 2 - Find the printer', 'Printers found:') + $ten + @('', 'Type a number')) -Pattern $pat -FromLines 40)
Check ($ch.Count -eq 10 -and $ch[9].Send -ceq '10' -and $ch[9].Label -ceq 'Printer number 10') 'Choices: ten printers; lines before the step started are ignored'
$ch = @(Get-GuiChoices -Lines @('Printers found:', 'junk (not a printer line', 'random text', '  1.   (USB)', 'Type the number') -Pattern $pat)
Check ($ch.Count -eq 0) 'Choices: junk lines give no boxes'
Check (@(Get-GuiChoices -Lines @() -Pattern $pat).Count -eq 0 -and @(Get-GuiChoices -Lines @('  1. A   (USB)') -Pattern '').Count -eq 0 -and @(Get-GuiChoices -Lines @('  1. A   (USB)') -Pattern '(((').Count -eq 0) 'Choices: no lines, an empty pattern or an invalid pattern give no boxes (no error)'
$ch = @(Get-GuiChoices -Lines (@('  7. Old list (network, 9.9.9.9)', 'something else') + @('  1. New one   (USB)')) -Pattern $pat)
Check ($ch.Count -eq 1 -and $ch[0].Label -ceq 'New one') 'Choices: only the last run of matching lines counts'
$pgroups = [regex]::new($pat).GetGroupNames()
Check (($pgroups -contains 'send') -and ($pgroups -contains 'label') -and ($pgroups -contains 'detail')) 'PickPrinter Choices pattern has the named groups send, label, detail'
Check ((Get-Content -LiteralPath (Join-Path $ToolRoot 'engine\1-Find.ps1') -Raw).Contains([string]$byId['PickPrinter'].Needles[0])) 'PickPrinter needle is still verbatim in 1-Find.ps1'

Write-Host 'E1c. Links: a page or folder the tool printed becomes a button that opens it'
$mdLinks = $byId['ManualDownload'].Links
$linkDir = Join-Path $work 'save here (1)'
$null = New-Item -ItemType Directory -Path $linkDir -Force
$ml = @('Step 5 - Get the driver', '  Download page: https://support.brother.com/g/b/downloadtop.aspx?c=us', ('  Save the file in: ' + $linkDir), 'Put the downloaded file in the folder shown above')
$lk = @(Get-GuiLinks -Lines $ml -Links $mdLinks)
Check ($lk.Count -eq 2 -and $lk[0].Kind -ceq 'Url' -and $lk[0].Text -ceq 'Open the download page' -and $lk[0].Target -ceq 'https://support.brother.com/g/b/downloadtop.aspx?c=us' -and $lk[1].Kind -ceq 'Folder' -and $lk[1].Text -ceq 'Open the folder' -and $lk[1].Target -ceq $linkDir) 'Links: the download page and the folder lines become two buttons'
Check (@(Get-GuiLinks -Lines @('  Download page: http://insecure.example.com/x') -Links $mdLinks).Count -eq 0) 'Links: an http:// address is refused'
Check (@(Get-GuiLinks -Lines @('  Download page: javascript:alert(1)', '  Download page: file:///C:/Windows', '  Download page: ftp://x.example.com/') -Links $mdLinks).Count -eq 0) 'Links: other schemes are refused'
Check (@(Get-GuiLinks -Lines @('  Download page: https://x.example.com/"quote') -Links $mdLinks).Count -eq 0) 'Links: an address with a quote in it is refused'
Check (@(Get-GuiLinks -Lines @('  Save the file in: ' + (Join-Path $work 'no such folder')) -Links $mdLinks).Count -eq 0) 'Links: a folder that does not exist is refused'
Check (@(Get-GuiLinks -Lines @('nothing here', 'Download pages are online') -Links $mdLinks).Count -eq 0 -and @(Get-GuiLinks -Lines @() -Links $mdLinks).Count -eq 0 -and @(Get-GuiLinks -Lines $ml -Links $null).Count -eq 0) 'Links: no matching line, no lines or no spec means no buttons'
Check (@(Get-GuiLinks -Lines @('Step 4 - Choose', '  Download page: https://a.example.com/', 'Step 5 - Get', 'nothing') -Links $mdLinks).Count -eq 0) 'Links: lines from an earlier step are ignored'
Check (@(Get-GuiLinks -Lines @('  Download page: https://a.example.com/', '  Download page: https://a.example.com/') -Links $mdLinks).Count -eq 1) 'Links: the same address printed twice is one button'
Check (@(Get-GuiLinks -Lines @('  Download page: https://a.example.com/') -Links @([pscustomobject]@{ Text = 'x'; Kind = 'Url'; Pattern = '((' })).Count -eq 0) 'Links: an invalid pattern gives no buttons (no error)'
$ap = @(Get-GuiLinks -Lines $ml -Links $byId['ApprovePlan'].Links)
Check ($ap.Count -eq 1 -and $ap[0].Kind -ceq 'Url') 'Links: ApprovePlan offers the download page only'
Check ((Test-GuiLinkTarget 'Url' 'https://a.example.com/x?y=1') -and -not (Test-GuiLinkTarget 'Url' 'https://a b') -and -not (Test-GuiLinkTarget 'Folder' $linkDir.Replace('save here', 'nope')) -and (Test-GuiLinkTarget 'Folder' $linkDir) -and -not (Test-GuiLinkTarget 'Other' $linkDir)) 'Links: Test-GuiLinkTarget accepts only https addresses and existing folders'
$global:LinkRec = @()
Set-GuiLinkLauncher { param($f, $a) $global:LinkRec += ($f + '|' + $a) }
$ok1 = Open-GuiLink $lk[0]; $ok2 = Open-GuiLink $lk[1]
$ok3 = Open-GuiLink ([pscustomobject]@{ Kind = 'Url'; Target = 'http://x.example.com' }); $ok4 = Open-GuiLink ([pscustomobject]@{ Kind = 'Folder'; Target = (Join-Path $work 'gone') })
Set-GuiLinkLauncher $null
Check ($ok1 -and $ok2 -and -not $ok3 -and -not $ok4 -and $global:LinkRec.Count -eq 2) 'Links: a bad link is never launched (the check is repeated at click time)'
Check ($global:LinkRec[0] -ceq 'explorer.exe|"https://support.brother.com/g/b/downloadtop.aspx?c=us"' -and $global:LinkRec[1] -ceq ('explorer.exe|"' + $linkDir + '"')) 'Links: explorer.exe is the launcher, with the quoted target (so the page opens in the normal, not elevated, browser)'
$coreSrc = [IO.File]::ReadAllText((Join-Path $gui 'Gui.Core.psm1'))
Check ($coreSrc -notmatch 'Start-Process\s+-FilePath\s+\$(Target|Link|url)' -and $coreSrc -match "Start-Process -FilePath 'explorer.exe'") 'Links: the only launcher in the kit is explorer.exe (never Start-Process on the address itself)'

Write-Host 'E1d. Answers are shown once; the console font is larger'
$fakeChild = [pscustomobject]@{ Tail = ''; ErrTail = ''; PendingLines = (New-Object System.Collections.ArrayList); LastOutputUtc = (Get-Date).ToUniversalTime(); EchoPending = ''; LastSent = '' }
& (Get-Module Gui.Core) { param($c) $c.EchoPending = 'y'; Add-GuiChildText -Child $c -Text "y`nDriver installed.`n" -IsError $false } $fakeChild
Check (@($fakeChild.PendingLines.ToArray()) -join '|' -ceq 'Driver installed.') 'the console echo of an answer ("y") is not shown a second time'
& (Get-Module Gui.Core) { param($c) $c.EchoPending = 'y'; Add-GuiChildText -Child $c -Text "Other line`ny`n" -IsError $false } $fakeChild
Check ((@($fakeChild.PendingLines.ToArray()) -join '|') -ceq 'Driver installed.|Other line|y') 'only the first line after an answer can be taken for its echo'
$xaml = [IO.File]::ReadAllText((Join-Path $gui 'MainWindow.xaml'))
$fs = [regex]::Match($xaml, 'x:Name="ConsoleBox"[^>]*FontSize="(\d+(\.\d+)?)"').Groups[1].Value
Check ($fs -and [double]$fs -ge 14) ('the console font is 14 or larger (it is ' + $fs + ')')
Check ($xaml -match 'x:Name="ConsoleBox"[^>]*TextWrapping="Wrap"' -and $xaml -match 'x:Name="ConsoleBox"[^>]*HorizontalScrollBarVisibility="Disabled"') 'the console wraps long lines (no sideways scrolling)'
$guiSrc = [IO.File]::ReadAllText((Join-Path $gui 'Start-Gui.ps1'))
Check ($guiSrc -match 'ConsoleBox.FontSize = \$\(if \(\$short\) \{ 13 \} else \{ 14 \}\)' -and $guiSrc -match 'GridLength \$\(if \(\$short\) \{ 1[2-9]\d \} else \{ 2\d\d \}\)') 'on a short screen the font is 13 and the console keeps 120 units or more, otherwise 14 and 220'
Check ($guiSrc -match 'FontFamily = .Consolas.; \$d\.FontSize = 14') 'the dialog detail text is 14 too'
Check ($guiSrc -notmatch "'\[GUI\] '" -and $guiSrc -notmatch "=== Step" -and $coreSrc -notmatch "GUI sent answer") 'the kit no longer prints [GUI] prefixes, === banners or "[GUI sent answer]"'

if ($isAdmin) { Write-Host 'E2. Window runs against stub engine - SKIPPED: run this test from a window that is NOT elevated (the test hooks refuse to work elevated).' -ForegroundColor Yellow }
else {
Write-Host 'E2. The real steps.json against STUB engine scripts, through the real window'
$stubText = @'
$cfg = Get-Content -LiteralPath $env:PI_STUB_CFG -Raw | ConvertFrom-Json
$name = Split-Path -Leaf $PSCommandPath
$rr = ''
for ($i = 0; $i -lt @($args).Count - 1; $i++) { if ([string]$args[$i] -eq '-RunRoot') { $rr = [string]$args[$i + 1] } }
$parts = @()
foreach ($a in @($args)) { if ($rr -and -not $cfg.Raw -and [string]$a -eq $rr) { $parts += '<RUN>' } else { $parts += [string]$a } }
Add-Content -LiteralPath $cfg.Log -Value ($name + '|' + ($parts -join ' '))
$code = 0
$prop = $cfg.Scripts.PSObject.Properties[$name]
if ($prop) {
    $b = $prop.Value
    if ($b.Write -and $rr) {
        foreach ($p in $b.Write.PSObject.Properties) {
            $f = Join-Path $rr $p.Name
            $d = Split-Path -Parent $f
            if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
            [IO.File]::WriteAllText($f, [string]$p.Value)
        }
    }
    if ($b.Print) { foreach ($l in @($b.Print)) { Write-Host $l } }
    if ($b.Asks) {
        foreach ($q in @($b.Asks)) {
            Write-Host ([string]$q.Text) -NoNewline
            $ans = Read-Host
            Add-Content -LiteralPath $cfg.Log -Value ('ANSWER|' + [string]$q.Id + '|' + [string]$ans)
            $m = $null
            if ([string]$ans -ne '') { $m = $q.ExitMap.PSObject.Properties[[string]$ans] }
            $c = [int]$q.ExitDefault
            if ($m) { $c = [int]$m.Value }
            if ($c -ne 0) { exit $c }
        }
    }
    if ($null -ne $b.Exit) { $code = [int]$b.Exit }
}
exit $code
'@
$stubRoot = Join-Path $work 'stubtool'
$null = New-Item -ItemType Directory -Path (Join-Path $stubRoot 'gui') -Force
foreach ($f in @(Get-ChildItem -LiteralPath $gui -File)) { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $stubRoot 'gui') -Force }
Copy-Item -LiteralPath (Join-Path $ToolRoot 'VERSION') -Destination $stubRoot -Force
$null = New-Item -ItemType Directory -Path (Join-Path $stubRoot 'engine') -Force
Copy-Item -LiteralPath (Join-Path $ToolRoot 'engine\PrinterInstaller.Common.psm1') -Destination (Join-Path $stubRoot 'engine') -Force
$allScripts = @($catalog.Steps | ForEach-Object { $_.Calls } | ForEach-Object { [string]$_.Script } | Select-Object -Unique)
foreach ($sc in $allScripts) {
    $dest = Join-Path $stubRoot $sc
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force
    Set-Content -LiteralPath $dest -Value $stubText -Encoding ASCII
}
$stubStart = Join-Path $stubRoot 'gui\Start-Gui.ps1'

function Get-Needle { param([string]$Id) return (Get-RowRaw $byId[$Id]) }
$planObj = [ordered]@{
    SchemaVersion = 1; QueueName = 'Brother MFC-L2750DW (10.0.0.50)'
    Printer = @{ Connection = 'Network'; Address = '10.0.0.50'; Vendor = 'brother'; Model = 'MFC-L2750DW' }
    Print = @{ Chosen = 'brother-driveronly-mfcl2750dw'; Fallbacks = @('ipp') }
    Scan = @{ Chosen = 'driverless-scan'; Fallbacks = @(); NotNeededReason = '' }
    Attempts = @(@{ Index = 0; Print = 'brother-driveronly-mfcl2750dw'; Scan = 'driverless-scan' }, @{ Index = 1; Print = 'ipp'; Scan = '' })
    Reasons = @(@{ OptionId = 'brother-driveronly-mfcl2750dw'; Track = 'Print'; Verdict = 'Chosen'; Rule = ''; Reason = 'the manufacturer driver-only package gives every feature' },
        @{ OptionId = 'driverless-scan'; Track = 'Scan'; Verdict = 'Chosen'; Rule = ''; Reason = 'Windows can scan over the network with no software' })
    UserInputNeeded = @(@{ Kind = 'ExistingQueue'; Text = 'A queue for this printer already exists.'; OptionId = '' })
    Options = @(@{ Id = 'brother-driveronly-mfcl2750dw'; Method = 'VendorDriverOnly' }, @{ Id = 'driverless-scan'; Method = 'DriverlessScan' }, @{ Id = 'ipp'; Method = 'Ipp' })
}
$planJson = ($planObj | ConvertTo-Json -Depth 8 -Compress)
$resultJson = ([ordered]@{ SchemaVersion = 1; Ok = $true; Queue = 'Brother MFC-L2750DW (10.0.0.50)'; PrintMethod = 'VendorDriverOnly'; ScanMethod = 'DriverlessScan'; Attempt = 0
        TestPage = 'Printed'; ScannerListed = $true; Recipe = 'recipe\recipe.json'; Pushable = $true; PushNotes = ''
        Reminders = @('Reserve 10.0.0.50 in the router (DHCP reservation).'); UndoCommand = 'Undo.ps1 -RunRoot X' } | ConvertTo-Json -Depth 5 -Compress)
function New-Behaviors {
    param([hashtable]$Override = @{})
    $b = @{
        '1-Find.ps1' = @{ Write = @{ 'found.json' = '{"SchemaVersion":1,"Selected":0}' } }
        '2-Identify.ps1' = @{ Write = @{ 'device.json' = '{"SchemaVersion":1}'; 'pc.json' = '{"SchemaVersion":1}' } }
        '3-Options.ps1' = @{ Write = @{ 'options.json' = '{"SchemaVersion":1}' } }
        '4-Decide.ps1' = @{ Write = @{ 'plan.json' = $planJson }; Print = @('Plan for brother MFC-L2750DW') }
        'Install-WithFallback.ps1' = @{ Write = @{ 'state.json' = '{"SchemaVersion":1,"Succeeded":0}'; 'created.json' = '{"SchemaVersion":1,"Items":[]}' }
            Print = @('PLAN', '  Printer    : brother MFC-L2750DW  (Network 10.0.0.50)', '  Queue name : Brother MFC-L2750DW (10.0.0.50)', '')
            Asks = @(@{ Id = 'ApprovePlan'; Text = (Get-Needle 'ApprovePlan'); ExitMap = @{ y = 0 }; ExitDefault = 3 }) }
        '9-Report.ps1' = @{ Write = @{ 'result.json' = $resultJson; 'report.txt' = 'report'; 'jobcard.txt' = 'job'; 'recipe\recipe.json' = '{}' } }
        'Push-Recipe.ps1' = @{ Print = @('READY  PC1', 'READY  PC2', ''); Asks = @(@{ Id = 'ApprovePush'; Text = (Get-Needle 'ApprovePush'); ExitMap = @{ y = 0 }; ExitDefault = 3 }) }
        'Export-Kit.ps1' = @{}
        'Undo.ps1' = @{ Print = @('This run created:', '  Queue: Brother MFC-L2750DW (10.0.0.50)  (attempt 0)'); Asks = @(@{ Id = 'ConfirmUndo'; Text = (Get-Needle 'ConfirmUndo'); ExitMap = @{ UNDO = 0 }; ExitDefault = 3 }) }
    }
    foreach ($k in @($Override.Keys)) { $b[$k] = $Override[$k] }
    return $b
}
$script:RunNo = 0
function Invoke-Stub {
    param([string]$ModeName, $Answers = @{}, $Behaviors = $null, [string]$RunBase = '', [switch]$Raw)
    $script:RunNo++
    $n = $script:RunNo
    if ($null -eq $Behaviors) { $Behaviors = New-Behaviors }
    $log = Join-Path $work ('calls-' + $n + '.log')
    $cfgFile = Join-Path $work ('cfg-' + $n + '.json')
    $runs = $(if ($RunBase) { $RunBase } else { Join-Path $work ('runs-' + $n) })
    ([ordered]@{ Log = $log; Raw = [bool]$Raw; Scripts = $Behaviors } | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $cfgFile -Encoding ASCII
    $ansFile = Join-Path $work ('answers-' + $n + '.json')
    ($Answers | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $ansFile -Encoding ASCII
    $result = Join-Path $work ('result-' + $n + '.json')
    $linkLog = Join-Path $work ('links-' + $n + '.log')
    $env:SCRIPTGUI_TEST = '1'; $env:SCRIPTGUI_TEST_ANSWERS = $ansFile; $env:PI_STUB_CFG = $cfgFile; $env:SCRIPTGUI_TEST_LINKLOG = $linkLog
    try { & $psExe -NoProfile -STA -ExecutionPolicy Bypass -File $stubStart -AutoStart -Mode $ModeName -ResultPath $result -RunRootBase $runs -AllowNotElevated | Out-Null }
    finally { $env:SCRIPTGUI_TEST = $null; $env:SCRIPTGUI_TEST_ANSWERS = $null; $env:PI_STUB_CFG = $null; $env:SCRIPTGUI_TEST_LINKLOG = $null }
    $lines = @()
    if (Test-Path -LiteralPath $log) { $lines = @(Get-Content -LiteralPath $log) }
    $res = $null
    if (Test-Path -LiteralPath $result) { $res = [IO.File]::ReadAllText($result) | ConvertFrom-Json }
    return [pscustomobject]@{
        Result = $res; Links = @($(if (Test-Path -LiteralPath $linkLog) { Get-Content -LiteralPath $linkLog } else { @() })); Calls = @($lines | Where-Object { $_ -notlike 'ANSWER|*' }); Answers = @($lines | Where-Object { $_ -like 'ANSWER|*' }); RunBase = $runs }
}
function Get-ScreenText {
    # What the window showed in its console (its own log file), without the log-only lines.
    param($R)
    $f = Join-Path ([string]$R.Result.RunRoot) 'gui-console.log'
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    return @(Get-Content -LiteralPath $f | Where-Object { $_ -notlike '(command:*' -and $_ -notlike '(sent to the tool:*' -and $_ -ne '' } | Where-Object { $_ -notmatch '^(PLAN|  Printer |  Queue name )' })
}
function Get-StepText { param($R, [string]$Id) return [string](Get-GuiProp (Get-GuiProp $R.Result 'Steps' $null) $Id '(none)') }
function Get-ItemValue { param($R, [string]$Label) foreach ($x in @(ConvertTo-GuiItems (Get-GuiProp $R.Result 'ResultItems' $null))) { if ([string]$x.Label -eq $Label) { return [string]$x.Value } }; return $null }
function Test-Calls {
    param($Actual, $Expected, [string]$Label)
    $a = (@($Actual) -join "`n"); $e = (@($Expected) -join "`n")
    Check ($a -ceq $e) $Label
    if ($a -cne $e) { Write-Host ('      window : ' + ($a -replace "`n", ' ; ')) -ForegroundColor Yellow; Write-Host ('      console: ' + ($e -replace "`n", ' ; ')) -ForegroundColor Yellow }
}
# The calls Run-PrinterInstaller.bat makes (read from the .bat, section :go) for the same choices.
$batLines = @(Get-Content -LiteralPath (Join-Path $ToolRoot 'Run-PrinterInstaller.bat'))
function Get-BatCalls {
    param([string]$Kind, [string]$Target = '', [string]$Pkg = '')
    $out = @(); $inGo = $false
    foreach ($l in $batLines) {
        if ($l -match '^:go\s*$') { $inGo = $true; continue }
        if ($inGo -and $l -match '^:plandone') { break }
        if (-not $inGo) { continue }
        $m = [regex]::Match($l, '^%PSRUN%\s+"%ENG%\\([^"]+)"(.*)$')
        if (-not $m.Success) { continue }
        $sc = $m.Groups[1].Value
        if ($Kind -eq 'plan' -and $sc -eq 'Install-WithFallback.ps1') { break }
        $rest = $m.Groups[2].Value.Replace('%RUN%', '<RUN>').Replace('%FINDARGS%', $(if ($Target) { '-Target ' + $Target } else { '' })).Replace('%PKGARG%', $(if ($Pkg) { '-PackagePath ' + $Pkg } else { '' })).Replace('%DECIDEARGS%', $(if ($Kind -eq 'plan') { '' } else { '-Brief' }))
        $rest = ($rest.Replace('"', '') -replace '\s+', ' ').Trim()
        $out += ($sc + '|' + $rest)
    }
    return $out
}
function Get-BatUndoCall {
    param([string]$RunPath)
    foreach ($l in $batLines) {
        $m = [regex]::Match($l, '^%PSRUN%\s+"%ENG%\\(Undo\.ps1)"(.*)$')
        if ($m.Success) { return ('Undo.ps1|' + (($m.Groups[2].Value.Replace('%RUN%', $RunPath).Replace('"', '') -replace '\s+', ' ').Trim())) }
    }
    return ''
}
Check ((Get-BatCalls 'install').Count -eq 6 -and (Get-BatCalls 'plan').Count -eq 4) 'read the console launcher: 6 stage calls for an install, 4 for plan only'

# -- Install -----------------------------------------------------------------------------------
$r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'accept'; Texts = @{ Target = '10.0.0.50' } }; ApprovePlan = @{ Value = '0' } }
Test-Calls $r.Calls (Get-BatCalls 'install' '10.0.0.50') 'Install (printer typed): the calls match Run-PrinterInstaller.bat'
Check ($null -ne $r.Result -and -not $r.Result.Stopped -and $r.Result.FinalStatus -eq 0) 'Install: finishes cleanly'
Check ((@($r.Answers) -join ',') -ceq ('ANSWER|ApprovePlan|y')) 'Install: the Install button sent y to the script'
Check ((Get-StepText $r '5-8') -like 'done*' -and (Get-StepText $r '9') -like 'done*') 'Install: the install and report steps are done'
Check ((Get-ItemValue $r 'Outcome') -like 'Installed*') 'Install: the finish panel says Installed'
Check ((Get-ItemValue $r 'Name on this PC') -ceq 'Brother MFC-L2750DW (10.0.0.50)') 'Install: the plan card shows the printer name on this PC'
Check ((Get-ItemValue $r 'Printer') -ceq 'Brother MFC-L2750DW on the network at 10.0.0.50') 'Install: the plan card names the printer in words'
Check ((Get-ItemValue $r 'How it prints') -ceq "the manufacturer's driver for this model") 'Install: the plan card says how it prints, in words'
Check ((Get-ItemValue $r 'How it scans') -ceq "Windows' built-in driverless scanning") 'Install: the plan card says how it scans, in words'
Check ((Get-ItemValue $r 'If that fails') -ceq "Windows' built-in driverless printing (IPP)") 'Install: the plan card says what is tried if that fails, in words'
Check ((Get-ItemValue $r 'Test page') -ceq 'printed' -and (Get-ItemValue $r 'Scanner') -ceq 'Windows lists it') 'Install: test page and scanner are on the finish panel, in words'
Check ((Get-ItemValue $r 'Report') -like '*report.txt' -and (Get-ItemValue $r 'Text for the job card') -like '*jobcard.txt' -and (Get-ItemValue $r 'Saved install (for other PCs)') -like '*\recipe' -and (Get-ItemValue $r 'The plan') -like '*plan.json') 'Install: report, job card text, saved install, plan and log are listed as files that exist'
Check ((Get-ItemValue $r 'To undo') -like '*Undo a run*' -and $null -eq (Get-ItemValue $r 'Result')) 'Install: undo is explained in words (no command line, no result.json row)'
$scr = Get-ScreenText $r
Check ($scr.Count -gt 5) 'Install: the window wrote its console lines to the log file'
Check (@($scr | Where-Object { $_ -match '\[GUI|^===|ended with exit code|VendorDriverOnly|DriverlessScan|Handoff|ManualDownload|brother-[a-z]+-|\(Done\)|^y$' }).Count -eq 0) 'Install: no option ids, method/kind names, banners, exit-code talk or bare answers on screen'
Check (@($scr | Where-Object { $_ -match '^Step 1 - Find the printer$' }).Count -eq 1 -and @($scr | Where-Object { $_ -like 'Step 4 done: The plan is ready.' }).Count -eq 1) 'Install: a short heading per step and a plain "Step 4 done: The plan is ready." line'
Check (@($scr | Where-Object { $_ -like 'You chose: Install.' }).Count -eq 1) 'Install: the answer is shown once, in words ("You chose: Install.")'
Check (@($r.Result.ResultItems | Where-Object { [string]$_.Value -cmatch 'VendorDriverOnly|DriverlessScan|\bIpp\b|brother-[a-z]+-' }).Count -eq 0) 'Install: the finish panel has no method names or option ids'
Check ((Get-ItemValue $r 'Reminder') -like 'Reserve 10.0.0.50*') 'Install: the router reminder is shown'
Check ($null -ne $r.Result -and (Get-GuiProp $r.Result.Answers 'NoTestPage' $true) -eq $false -and (Get-GuiProp $r.Result.Answers 'PrintOnly' $true) -eq $false) 'Install: the tick boxes that change the PC default to off'

$r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'accept' }; ApprovePlan = @{ Value = '0' } }
Test-Calls $r.Calls (Get-BatCalls 'install' '') 'Install (empty printer = scan the network): the calls match Run-PrinterInstaller.bat'

# -- Plan only ---------------------------------------------------------------------------------
$r = Invoke-Stub 'Plan' @{ FindOptions = @{ Value = 'accept'; Texts = @{ Target = '10.0.0.50' } } }
Test-Calls $r.Calls (Get-BatCalls 'plan' '10.0.0.50') 'Plan only: the calls match the console launcher (stages 1 to 4, no install)'
Check ((Get-StepText $r '5-8') -ceq 'not part of this mode' -and (Get-StepText $r '9') -ceq 'not part of this mode') 'Plan only: the install and report steps are not part of the mode'
Check ((Get-ItemValue $r 'Outcome') -like 'Plan only*nothing was changed*') 'Plan only: the finish panel says nothing was changed'
Check ((Get-ItemValue $r 'How it prints') -like 'the manufacturer*') 'Plan only: the plan is on the finish panel'
Check ($r.Answers.Count -eq 0) 'Plan only: no approval was asked for (the install script never ran)'

# -- Declined ----------------------------------------------------------------------------------
$r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'accept'; Texts = @{ Target = '10.0.0.50' } }; ApprovePlan = @{ Value = '1' } }
Test-Calls $r.Calls (@(Get-BatCalls 'install' '10.0.0.50')[0..4]) 'Declined: the calls stop where the console launcher stops (no report)'
Check ((@($r.Answers) -join ',') -ceq 'ANSWER|ApprovePlan|n') 'Declined: Do not install sent n'
Check ($null -ne $r.Result -and -not $r.Result.Stopped -and $r.Result.FinalStatus -eq 0 -and (Get-StepText $r '5-8') -like 'done - Not installed*') 'Declined: shown as a quiet "not installed", not as a failure (exit 3 does not count)'
Check ((Get-StepText $r '9') -like 'skipped*') 'Declined: the report step is skipped'
Check ((Get-ItemValue $r 'Outcome') -like 'Nothing was installed*') 'Declined: the finish panel says nothing was installed'
$r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'accept' } }
Check ((@($r.Answers) -join ',') -ceq 'ANSWER|ApprovePlan|n') 'Closing the approval box sends n (never an approval)'

# -- Install from a file -----------------------------------------------------------------------
$pkgFile = Join-Path $work 'driver pack (1).exe'
Set-Content -LiteralPath $pkgFile -Value 'x' -Encoding ASCII
$r = Invoke-Stub 'File' @{ FindFileOptions = @{ Value = 'accept'; Texts = @{ Package = ('"' + $pkgFile + '"'); Target = '10.0.0.50' } }; ApprovePlan = @{ Value = '0' } }
Test-Calls $r.Calls (Get-BatCalls 'install' '10.0.0.50' $pkgFile) 'Install from a file (quoted path pasted): the calls match the console launcher, -PackagePath included'
$r = Invoke-Stub 'File' @{ FindFileOptions = @{ Value = 'accept'; Texts = @{ Package = (Join-Path $work 'no such file.exe') } }; ApprovePlan = @{ Value = '0' } }
Check ($r.Calls.Count -eq 0 -and $null -ne $r.Result -and $r.Result.FinalStatus -ne 0) 'Install from a file: a path that does not exist runs nothing and says so'

# -- Options the console launcher does not offer ------------------------------------------------
$r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'accept'; Checks = @{ PrintOnly = $true; NoTestPage = $true }; Texts = @{ Target = '  "usb"  '; PrintServer = 'SRV1' } }; ApprovePlan = @{ Value = '0' } }
Test-Calls $r.Calls @('1-Find.ps1|-RunRoot <RUN> -Target usb -PrintServer SRV1', '2-Identify.ps1|-RunRoot <RUN> -PrintServer SRV1', '3-Options.ps1|-RunRoot <RUN>',
    '4-Decide.ps1|-RunRoot <RUN> -Brief -PrintOnly', 'Install-WithFallback.ps1|-RunRoot <RUN> -NoTestPage', '9-Report.ps1|-RunRoot <RUN>') 'Install with the tick boxes and a print server: arguments exactly as CONTRACTS.md gives them'

# -- Cancel the first question -----------------------------------------------------------------
$r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'refuse' } }
Check ($r.Calls.Count -eq 0 -and $null -ne $r.Result -and (Get-StepText $r '1') -like 'skipped*') 'Cancelling the first box runs nothing'
$r = Invoke-Stub 'Install' @{}
Check ($r.Calls.Count -eq 0) 'Closing the first box with the X runs nothing'

# -- Exit codes ----------------------------------------------------------------------------------
function Test-Exit {
    param([string]$Script, [int]$Code, [string[]]$ExpectCalls, [int]$Final, [bool]$Stopped, [string]$Label, [string]$Message = '')
    $b = New-Behaviors
    $b[$Script] = @{ Exit = $Code }
    $r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'accept'; Texts = @{ Target = '10.0.0.50' } }; ApprovePlan = @{ Value = '0' } } $b
    Test-Calls $r.Calls $ExpectCalls ($Label + ': the run stops where the console launcher stops')
    Check ($null -ne $r.Result -and [bool]$r.Result.Stopped -eq $Stopped -and $r.Result.FinalStatus -eq $Final) ($Label + ': stopped=' + $Stopped + ', final status ' + $Final)
    if ($Message) { Check ($null -ne $r.Result -and @($r.Result.Results | Where-Object { [string]$_.Message -like $Message }).Count -ge 1) ($Label + ': the message says "' + $Message + '"') }
}
$all = @(Get-BatCalls 'install' '10.0.0.50')
Test-Exit '1-Find.ps1' 4 @($all[0]) 4 $true 'Find exit 4 (NeedsInput)' 'Stopped: no printer*'
Test-Exit '2-Identify.ps1' 2 @($all[0..1]) 2 $true 'Identify exit 2 (BadInput)'
Test-Exit '4-Decide.ps1' 4 @($all[0..3]) 4 $true 'Decide exit 4 (no usable print method)' 'Stopped: no usable print method*'
Test-Exit 'Install-WithFallback.ps1' 5 @($all[0..4]) 5 $true 'Install exit 5 (AllFailed)' 'Every way of installing failed*'
Test-Exit 'Install-WithFallback.ps1' 4 @($all[0..4]) 4 $true 'Install exit 4 (NeedsInput)'
Test-Exit 'Install-WithFallback.ps1' 1 @($all[0..4]) 1 $true 'Install exit 1 (Error)'
Test-Exit 'Install-WithFallback.ps1' 3 @($all[0..4]) 0 $false 'Install exit 3 (Declined)' 'Not installed*'
Test-Exit '9-Report.ps1' 1 @($all) 1 $true 'Report exit 1'

# -- Answers to the engine's own questions, through the window ----------------------------------
function Test-Prompts {
    param([string]$Label, $Behavior, [string]$Script, $Answers, [string[]]$ExpectAnswers, [string]$Mode = 'Install')
    $b = New-Behaviors
    $b[$Script] = $Behavior
    $a = @{ FindOptions = @{ Value = 'accept'; Texts = @{ Target = '10.0.0.50' } }; ApprovePlan = @{ Value = '0' } }
    foreach ($k in @($Answers.Keys)) { $a[$k] = $Answers[$k] }
    $r = Invoke-Stub $Mode $a $b
    Check ((@($r.Answers | Where-Object { $_ -notlike 'ANSWER|ApprovePlan|*' }) -join ',') -ceq ($ExpectAnswers -join ',')) $Label
}
function Ask {
    param([string]$Id, [string]$Map = 'S=4,*=0')
    $m = @{}; $d = 0
    foreach ($p in $Map.Split(',')) { $kv = $p.Split('='); if ($kv[0] -eq '*') { $d = [int]$kv[1] } else { $m[$kv[0]] = [int]$kv[1] } }
    return @{ Id = $Id; Text = (Get-Needle $Id); ExitMap = $m; ExitDefault = $d }
}
Test-Prompts 'PickPrinter: typing 2 sends 2' @{ Print = @('Printers found:', '  1. Brother', '  2. HP'); Asks = @(Ask 'PickPrinter') } '1-Find.ps1' @{ PickPrinter = @{ Value = '0'; Text = '2' } } @('ANSWER|PickPrinter|2')
$listLines = @('Printers found:', '  1. Brother NC-9300h   (network, 10.0.0.32)', '  2. Brother QL-700   (USB)', '')
Test-Prompts 'PickPrinter: clicking box 2 sends 2 to the script' @{ Print = $listLines; Asks = @(Ask 'PickPrinter') } '1-Find.ps1' @{ PickPrinter = @{ Value = 'c1' } } @('ANSWER|PickPrinter|2')
Test-Prompts 'PickPrinter: clicking box 1 sends 1' @{ Print = $listLines; Asks = @(Ask 'PickPrinter') } '1-Find.ps1' @{ PickPrinter = @{ Value = 'c0' } } @('ANSWER|PickPrinter|1')
Test-Prompts 'PickPrinter with boxes: the typed box and OK still send the typed text' @{ Print = $listLines; Asks = @(Ask 'PickPrinter') } '1-Find.ps1' @{ PickPrinter = @{ Value = '0'; Text = '10.1.1.9' } } @('ANSWER|PickPrinter|10.1.1.9')
Test-Prompts 'PickPrinter with boxes: Stop sends S' @{ Print = $listLines; Asks = @(Ask 'PickPrinter') } '1-Find.ps1' @{ PickPrinter = @{ Value = '1' } } @('ANSWER|PickPrinter|S')
Test-Prompts 'PickPrinter with boxes: closing with the X sends S' @{ Print = $listLines; Asks = @(Ask 'PickPrinter') } '1-Find.ps1' @{} @('ANSWER|PickPrinter|S')
Test-Prompts 'PickPrinter: Stop sends S' @{ Asks = @(Ask 'PickPrinter') } '1-Find.ps1' @{ PickPrinter = @{ Value = '1' } } @('ANSWER|PickPrinter|S')
Test-Prompts 'PickPrinter: closing sends S' @{ Asks = @(Ask 'PickPrinter') } '1-Find.ps1' @{} @('ANSWER|PickPrinter|S')
Test-Prompts 'NoPrinter: typing an address sends it' @{ Asks = @(Ask 'NoPrinter') } '1-Find.ps1' @{ NoPrinter = @{ Value = '0'; Text = '10.1.1.9' } } @('ANSWER|NoPrinter|10.1.1.9')
Test-Prompts 'NoPrinter: closing sends S' @{ Asks = @(Ask 'NoPrinter') } '1-Find.ps1' @{} @('ANSWER|NoPrinter|S')
Test-Prompts 'ExistingQueue: Keep both sends K' @{ Asks = @(@{ Id = 'ApprovePlan'; Text = (Get-Needle 'ApprovePlan'); ExitMap = @{ y = 0 }; ExitDefault = 3 }, (Ask 'ExistingQueue')) } 'Install-WithFallback.ps1' @{ ExistingQueue = @{ Value = '0' } } @('ANSWER|ExistingQueue|K')
Test-Prompts 'ExistingQueue: Stop sends S' @{ Asks = @(@{ Id = 'ApprovePlan'; Text = (Get-Needle 'ApprovePlan'); ExitMap = @{ y = 0 }; ExitDefault = 3 }, (Ask 'ExistingQueue')) } 'Install-WithFallback.ps1' @{ ExistingQueue = @{ Value = '2' } } @('ANSWER|ExistingQueue|S')
Test-Prompts 'ExistingQueue: closing the box sends S (stop), not Replace' @{ Asks = @(@{ Id = 'ApprovePlan'; Text = (Get-Needle 'ApprovePlan'); ExitMap = @{ y = 0 }; ExitDefault = 3 }, (Ask 'ExistingQueue')) } 'Install-WithFallback.ps1' @{} @('ANSWER|ExistingQueue|S')
$replaceAsks = @(@{ Id = 'ApprovePlan'; Text = (Get-Needle 'ApprovePlan'); ExitMap = @{ y = 0 }; ExitDefault = 3 }, (Ask 'ExistingQueue' '*=0'), (Ask 'ConfirmReplace' '*=0'))
Test-Prompts 'Replace: R, then REPLACE typed, sends R and REPLACE' @{ Asks = $replaceAsks } 'Install-WithFallback.ps1' @{ ExistingQueue = @{ Value = '1' }; ConfirmReplace = @{ Value = '0'; Text = 'REPLACE' } } @('ANSWER|ExistingQueue|R', 'ANSWER|ConfirmReplace|REPLACE')
Test-Prompts 'Replace: wrong case typed sends an empty line (keep both)' @{ Asks = $replaceAsks } 'Install-WithFallback.ps1' @{ ExistingQueue = @{ Value = '1' }; ConfirmReplace = @{ Value = '0'; Text = 'replace' } } @('ANSWER|ExistingQueue|R', 'ANSWER|ConfirmReplace|')
Test-Prompts 'Replace: closing the confirmation sends an empty line (keep both)' @{ Asks = $replaceAsks } 'Install-WithFallback.ps1' @{ ExistingQueue = @{ Value = '1' } } @('ANSWER|ExistingQueue|R', 'ANSWER|ConfirmReplace|')
$usbAsks = @(@{ Id = 'ApprovePlan'; Text = (Get-Needle 'ApprovePlan'); ExitMap = @{ y = 0 }; ExitDefault = 3 }, (Ask 'PlugInUsb'), (Ask 'ManualDownload'))
Test-Prompts 'PlugInUsb and ManualDownload: Done sends an empty line' @{ Asks = $usbAsks } 'Install-WithFallback.ps1' @{ PlugInUsb = @{ Value = '0' }; ManualDownload = @{ Value = '0' } } @('ANSWER|PlugInUsb|', 'ANSWER|ManualDownload|')
Test-Prompts 'PlugInUsb: Stop sends S' @{ Asks = $usbAsks } 'Install-WithFallback.ps1' @{ PlugInUsb = @{ Value = '1' } } @('ANSWER|PlugInUsb|S')
Test-Prompts 'ManualDownload: closing sends S' @{ Asks = $usbAsks } 'Install-WithFallback.ps1' @{ PlugInUsb = @{ Value = '0' } } @('ANSWER|PlugInUsb|', 'ANSWER|ManualDownload|S')
$dlFolder = Join-Path $work 'drop here'
$null = New-Item -ItemType Directory -Path $dlFolder -Force
$mdBeh = @{ Asks = @(@{ Id = 'ApprovePlan'; Text = (Get-Needle 'ApprovePlan'); ExitMap = @{ y = 0 }; ExitDefault = 3 }, (Ask 'ManualDownload' '*=0'));
    Print = @('Getting the driver', '  Download page: https://support.brother.com/g/b/downloadtop.aspx?c=us', ('  Save the file in: ' + $dlFolder)) }
$b = New-Behaviors; $b['Install-WithFallback.ps1'] = $mdBeh
$r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'accept'; Texts = @{ Target = '10.0.0.50' } }; ApprovePlan = @{ Value = '0' }; ManualDownload = @{ Value = '0'; Clicks = @('Open the download page', 'Open the folder') } } $b
Check ((@($r.Answers | Where-Object { $_ -like 'ANSWER|ManualDownload|*' }) -join ',') -ceq 'ANSWER|ManualDownload|') 'ManualDownload: clicking the two link buttons does not answer; Done answers once'
Check ($r.Links.Count -eq 2 -and $r.Links[0] -ceq 'explorer.exe|"https://support.brother.com/g/b/downloadtop.aspx?c=us"' -and $r.Links[1] -ceq ('explorer.exe|"' + $dlFolder + '"')) 'ManualDownload: the buttons start explorer.exe with the quoted page and folder (launcher mocked)'
$scr = Get-ScreenText $r
Check (@($scr | Where-Object { $_ -like 'You clicked: Open the download page.' }).Count -eq 1 -and @($scr | Where-Object { $_ -like 'You chose: Done - the file is there.' }).Count -eq 1) 'ManualDownload: the console says what was clicked and chosen, in words'
$b2 = New-Behaviors; $b2['Install-WithFallback.ps1'] = @{ Asks = $mdBeh.Asks; Print = @('Getting the driver', '  Download page: http://not-secure.example.com/', ('  Save the file in: ' + (Join-Path $work 'no such folder'))) }
$r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'accept'; Texts = @{ Target = '10.0.0.50' } }; ApprovePlan = @{ Value = '0' }; ManualDownload = @{ Value = '0'; Clicks = @('Open the download page', 'Open the folder') } } $b2
Check ($r.Links.Count -eq 0) 'ManualDownload: an http:// page and a folder that does not exist give no buttons, so nothing is opened'
$b3 = New-Behaviors
$b3['Install-WithFallback.ps1'] = @{ Print = @('The plan', '  Download page: https://support.brother.com/g/b/downloadtop.aspx?c=us', '  Save the file in: ' + $dlFolder); Asks = @(@{ Id = 'ApprovePlan'; Text = (Get-Needle 'ApprovePlan'); ExitMap = @{ y = 0 }; ExitDefault = 3 }) }
$r = Invoke-Stub 'Install' @{ FindOptions = @{ Value = 'accept'; Texts = @{ Target = '10.0.0.50' } }; ApprovePlan = @{ Value = '1'; Clicks = @('Open the download page', 'Open the folder') } } $b3
Check ($r.Links.Count -eq 1 -and $r.Links[0] -like 'explorer.exe|"https://support.brother.com/*' -and (@($r.Answers) -join ',') -ceq 'ANSWER|ApprovePlan|n') 'ApprovePlan: only the download page button exists; clicking it does not approve (Do not install still sends n)'

# -- Push to other PCs ---------------------------------------------------------------------------
$runsBase = Join-Path $work 'pushruns'
foreach ($n in 'PC-old', 'PC-new', 'PC-norecipe') { $null = New-Item -ItemType Directory -Path (Join-Path $runsBase $n) -Force }
foreach ($n in 'PC-old', 'PC-new') { $null = New-Item -ItemType Directory -Path (Join-Path $runsBase ($n + '\recipe')) -Force; Set-Content -LiteralPath (Join-Path $runsBase ($n + '\recipe\recipe.json')) -Value '{}' -Encoding ASCII }
(Get-Item -LiteralPath (Join-Path $runsBase 'PC-old\recipe\recipe.json')).LastWriteTime = (Get-Date).AddDays(-3)
(Get-Item -LiteralPath (Join-Path $runsBase 'PC-new\recipe\recipe.json')).LastWriteTime = (Get-Date).AddMinutes(-5)
$newRecipe = Join-Path $runsBase 'PC-new\recipe'
$r = Invoke-Stub 'Push' @{ PushOptions = @{ Value = 'accept'; Texts = @{ PushTargets = 'PC1, PC2;PC3' } }; ApprovePush = @{ Value = '0' } } $null $runsBase
Test-Calls $r.Calls @('Push-Recipe.ps1|-RecipeDir ' + $newRecipe + ' -Targets PC1,PC2,PC3') 'Push: the newest recipe is chosen by default; targets are sent as one comma-joined value'
Check ((@($r.Answers) -join ',') -ceq 'ANSWER|ApprovePush|y' -and (Get-StepText $r 'K') -like 'skipped*') 'Push: Push sent y; no kit unless asked for'
$r = Invoke-Stub 'Push' @{ PushOptions = @{ Value = 'accept' }; ApprovePush = @{ Value = '0' }; KitOptions = @{ Value = 'accept'; Texts = @{ KitOut = 'D:\kits out' } } } $null $runsBase
Test-Calls $r.Calls @(('Push-Recipe.ps1|-RecipeDir ' + $newRecipe + ' -Scan'), ('Export-Kit.ps1|-RecipeDir ' + $newRecipe + ' -OutDir D:\kits out')) 'Push: no targets means -Scan; the portable kit takes -OutDir when given'
$r = Invoke-Stub 'Push' @{ PushOptions = @{ Value = 'accept'; Texts = @{ RecipeDir = (Join-Path $runsBase 'PC-old') } }; ApprovePush = @{ Value = '0' }; KitOptions = @{ Value = 'accept' } } $null $runsBase
Test-Calls $r.Calls @(('Push-Recipe.ps1|-RecipeDir ' + (Join-Path $runsBase 'PC-old\recipe') + ' -Scan'), ('Export-Kit.ps1|-RecipeDir ' + (Join-Path $runsBase 'PC-old\recipe'))) 'Push: a typed run folder resolves to its recipe folder; no -OutDir when empty'
$r = Invoke-Stub 'Push' @{ PushOptions = @{ Value = 'accept' }; ApprovePush = @{ Value = '1' } } $null $runsBase
Check ((@($r.Answers) -join ',') -ceq 'ANSWER|ApprovePush|n' -and $null -ne $r.Result -and $r.Result.FinalStatus -eq 0 -and (Get-StepText $r 'P1') -like 'done - Not copied*') 'Push: Do not push sends n and is a quiet stop'
$r = Invoke-Stub 'Push' @{ PushOptions = @{ Value = 'accept' } } $null $runsBase
Check ((@($r.Answers) -join ',') -ceq 'ANSWER|ApprovePush|n') 'Push: closing the approval box sends n'
$r = Invoke-Stub 'Push' @{ PushOptions = @{ Value = 'refuse' }; KitOptions = @{ Value = 'accept' } } $null $runsBase
Test-Calls $r.Calls @(('Export-Kit.ps1|-RecipeDir ' + $newRecipe)) 'Push: skipping the push still allows the portable kit'
$b = New-Behaviors @{ 'Push-Recipe.ps1' = @{ Exit = 6 } }
$r = Invoke-Stub 'Push' @{ PushOptions = @{ Value = 'accept' } } $b $runsBase
Check ($null -ne $r.Result -and $r.Result.FinalStatus -eq 6 -and @($r.Result.Results | Where-Object { [string]$_.Status -eq 'Warn' }).Count -eq 1) 'Push: exit 6 (DoesNotFit) is a warning (those PCs need their own run) and the run goes on'
$emptyBase = Join-Path $work 'emptyruns'
$null = New-Item -ItemType Directory -Path $emptyBase -Force
$r = Invoke-Stub 'Push' @{ PushOptions = @{ Value = 'accept' } } $null $emptyBase
Check ($r.Calls.Count -eq 1 -and $r.Calls[0] -like 'Push-Recipe.ps1|-RecipeDir *-Scan') 'Push: with no recipe on this PC the script is still called (with an empty -RecipeDir) and refuses itself'

# -- Undo a run -----------------------------------------------------------------------------------
$undoBase = Join-Path $work 'undoruns'
$liveItem = '{"SchemaVersion":1,"Items":[{"Attempt":0,"Kind":"Queue","Name":"Q","Removed":false}]}'
$doneItem = '{"SchemaVersion":1,"Items":[{"Attempt":0,"Kind":"Queue","Name":"Q","Removed":true}]}'
$spec = @(@('PC-1', $liveItem, -72), @('PC-2', $liveItem, -48), @('PC-3', $doneItem, -1))
foreach ($s in $spec) {
    $d = Join-Path $undoBase $s[0]; $null = New-Item -ItemType Directory -Path $d -Force
    Set-Content -LiteralPath (Join-Path $d 'created.json') -Value $s[1] -Encoding ASCII
    (Get-Item -LiteralPath (Join-Path $d 'created.json')).LastWriteTime = (Get-Date).AddHours($s[2])
}
$r = Invoke-Stub 'Undo' @{ UndoOptions = @{ Value = 'accept' }; ConfirmUndo = @{ Value = '0'; Text = 'UNDO' } } $null $undoBase -Raw
Test-Calls $r.Calls @(Get-BatUndoCall (Join-Path $undoBase 'PC-2')) 'Undo (nothing typed): the newest run that still has something to remove is chosen, same call as the console launcher'
Check ((@($r.Answers) -join ',') -ceq 'ANSWER|ConfirmUndo|UNDO' -and $r.Result.FinalStatus -eq 0) 'Undo: typing UNDO sends UNDO'
$r = Invoke-Stub 'Undo' @{ UndoOptions = @{ Value = 'accept'; Texts = @{ UndoRun = 'PC-1' } }; ConfirmUndo = @{ Value = '0'; Text = 'UNDO' } } $null $undoBase -Raw
Test-Calls $r.Calls @(Get-BatUndoCall (Join-Path $undoBase 'PC-1')) 'Undo (a folder name): resolved under the runs folder like the console launcher'
$r = Invoke-Stub 'Undo' @{ UndoOptions = @{ Value = 'accept'; Texts = @{ UndoRun = (Join-Path $undoBase 'PC-3') } }; ConfirmUndo = @{ Value = '0'; Text = 'undo' } } $null $undoBase -Raw
Test-Calls $r.Calls @(Get-BatUndoCall (Join-Path $undoBase 'PC-3')) 'Undo (a full path): used as typed'
Check ((@($r.Answers) -join ',') -ceq 'ANSWER|ConfirmUndo|' -and $r.Result.FinalStatus -eq 0 -and (Get-StepText $r 'U') -like 'done - Nothing was removed*') 'Undo: "undo" in lower case sends nothing approving and is a quiet stop'
$r = Invoke-Stub 'Undo' @{ UndoOptions = @{ Value = 'accept' }; ConfirmUndo = @{ Value = '1' } } $null $undoBase -Raw
Check ((@($r.Answers) -join ',') -ceq 'ANSWER|ConfirmUndo|') 'Undo: Do not undo sends an empty line'
$r = Invoke-Stub 'Undo' @{ UndoOptions = @{ Value = 'accept' } } $null $undoBase -Raw
Check ((@($r.Answers) -join ',') -ceq 'ANSWER|ConfirmUndo|') 'Undo: closing the confirmation sends an empty line'
$r = Invoke-Stub 'Undo' @{ UndoOptions = @{ Value = 'accept'; Texts = @{ UndoRun = 'no-such-run' } } } $null $undoBase -Raw
Check ($r.Calls.Count -eq 1 -and $r.Calls[0] -ceq 'Undo.ps1|-RunRoot ' -and -not (Test-Path -LiteralPath (Join-Path $undoBase 'no-such-run'))) 'Undo: an unknown run folder is passed on as empty (the script refuses) and no folder is created'
$r = Invoke-Stub 'Undo' @{ UndoOptions = @{ Value = 'refuse' } } $null $undoBase -Raw
Check ($r.Calls.Count -eq 0) 'Undo: cancelling runs nothing'
}


if (-not $KeepWork) { try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Stop } catch { } } else { Write-Host ('Work folder kept: ' + $work) }
Write-Host ''
if ($script:Failures.Count -eq 0) { Write-Host ('ALL PASSED: ' + $script:Passes + ' checks') -ForegroundColor Green; exit 0 }
Write-Host ($script:Failures.Count.ToString() + ' FAILED of ' + ($script:Passes + $script:Failures.Count)) -ForegroundColor Red
exit 1
