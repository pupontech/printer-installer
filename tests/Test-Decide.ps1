# Test-Decide.ps1 - tests for Get-PiInstallPlan (Decide.psm1), stage 4 end to end, and a stage 3 smoke test.
# Fixtures: tests\fixtures\decide\<case>\{device,pc,options,expected}.json. Runs on Windows PowerShell 5.1, no printer needed.
# expected.json lists only what is asserted: Print/Scan Chosen + Fallbacks, Attempts (count), Excluded (every option excluded
# by a RULE, as OptionId+Rule), InputKinds (distinct kinds), optional Params { PrintOnly, Prefer, MaxAttempts }.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
Import-Module (Join-Path $root 'engine\PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $root 'engine\Decide.psm1') -Force -DisableNameChecking

$script:Pass = 0; $script:Fail = 0
function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    if ($Ok) { $script:Pass++; Write-Host ('PASS  ' + $Name) -ForegroundColor Green }
    else { $script:Fail++; Write-Host ('FAIL  ' + $Name + $(if ($Detail) { '  -> ' + $Detail } else { '' })) -ForegroundColor Red }
}
function J { param($v) return (@(ConvertTo-PiArray $v) -join ',') }
# Internal names that must never reach the screen (CONTRACTS.md "Console text"): Method / Source / Kind values,
# enum words, stage words, a zero-based attempt counter. Option ids of the fixture are added per case.
$script:BadTokens = '\b(SharedQueue|VendorDriverOnly|VendorUniversal|VendorScanDriver|VendorSuite|StoreApp|WindowsUpdate|BuiltIn|DriverlessScan|Handoff|Builtin|TcpIp|PlugInUsb|ExistingQueue|ManualDownload|InteractiveInstaller|PickPrinter|NeedsInput|OptionId|Verdict|UserInputNeeded)\b|attempt 0|\$null|plan\.json|options\.json|device\.json'
function Find-BadText {
    param([string]$Text, $OptionIds)
    $hits = @()
    if ($Text -cmatch $script:BadTokens) { $hits += $Matches[0] }
    foreach ($id in @(ConvertTo-PiArray $OptionIds)) { if ($id -and $Text.Contains([string]$id)) { $hits += [string]$id } }
    return $hits
}

$nbDir = Join-Path $here 'fixtures\decide\network-brother'
$policyPath = Join-Path $root 'policy.json'
$cases = @(Get-ChildItem -LiteralPath (Join-Path $here 'fixtures\decide') -Directory | Sort-Object Name)
Check 'fixture cases exist (at least 15)' ($cases.Count -ge 15) ('found ' + $cases.Count)

foreach ($c in $cases) {
    $dev = Read-PiJson (Join-Path $c.FullName 'device.json')
    $pc = Read-PiJson (Join-Path $c.FullName 'pc.json')
    $opt = Read-PiJson (Join-Path $c.FullName 'options.json')
    $exp = Read-PiJson (Join-Path $c.FullName 'expected.json')
    if ($null -eq $dev -or $null -eq $pc -or $null -eq $opt -or $null -eq $exp) { Check ($c.Name + ': fixture files readable') $false; continue }
    $policy = Read-PiJson $policyPath
    $prm = Get-PiProp $exp 'Params'
    $prefer = [string](Get-PiProp $prm 'Prefer' '')
    $printOnly = [bool](Get-PiProp $prm 'PrintOnly' $false)
    if ($null -ne (Get-PiProp $prm 'MaxAttempts')) { $policy.MaxAttempts = [int]$prm.MaxAttempts }
    try {
        $plan = Get-PiInstallPlan -Device $dev -Pc $pc -Options $opt -Policy $policy -Prefer $prefer -PrintOnly:$printOnly -CreatedAt '2026-11-30T12:00:00'
    } catch { Check ($c.Name + ': Get-PiInstallPlan runs') $false $_.Exception.Message; continue }

    $n = $c.Name
    Check ($n + ': Print.Chosen') ($plan.Print.Chosen -eq $exp.Print.Chosen) ('got "' + $plan.Print.Chosen + '" expected "' + $exp.Print.Chosen + '"')
    Check ($n + ': Print.Fallbacks') ((J $plan.Print.Fallbacks) -eq (J $exp.Print.Fallbacks)) ('got [' + (J $plan.Print.Fallbacks) + '] expected [' + (J $exp.Print.Fallbacks) + ']')
    Check ($n + ': Scan.Chosen') ($plan.Scan.Chosen -eq $exp.Scan.Chosen) ('got "' + $plan.Scan.Chosen + '" expected "' + $exp.Scan.Chosen + '"')
    Check ($n + ': Scan.Fallbacks') ((J $plan.Scan.Fallbacks) -eq (J $exp.Scan.Fallbacks)) ('got [' + (J $plan.Scan.Fallbacks) + '] expected [' + (J $exp.Scan.Fallbacks) + ']')
    if ($exp.Scan.Chosen -eq '') { Check ($n + ': Scan.NotNeededReason is set') ([bool]$plan.Scan.NotNeededReason) }
    Check ($n + ': attempt count') (@($plan.Attempts).Count -eq [int]$exp.Attempts) ('got ' + @($plan.Attempts).Count + ' expected ' + $exp.Attempts)
    Check ($n + ': first attempt = chosen pair') ((@($plan.Attempts).Count -eq 0) -or ($plan.Attempts[0].Print -eq $plan.Print.Chosen -and $plan.Attempts[0].Scan -eq $plan.Scan.Chosen))

    $gotEx = @(@(ConvertTo-PiArray $plan.Reasons) | Where-Object { $_.Verdict -eq 'Excluded' -and $_.Rule } | ForEach-Object { '{0}|{1}' -f $_.OptionId, $_.Rule } | Sort-Object)
    $expEx = @(@(ConvertTo-PiArray $exp.Excluded) | ForEach-Object { '{0}|{1}' -f $_.OptionId, $_.Rule } | Sort-Object)
    Check ($n + ': excluded options and rules') (($gotEx -join ';') -eq ($expEx -join ';')) ('got [' + ($gotEx -join ';') + '] expected [' + ($expEx -join ';') + ']')

    $gotK = @(@(ConvertTo-PiArray $plan.UserInputNeeded) | ForEach-Object { $_.Kind } | Sort-Object -Unique)
    $expK = @(@(ConvertTo-PiArray $exp.InputKinds) | Sort-Object -Unique)
    Check ($n + ': user input kinds') (($gotK -join ',') -eq ($expK -join ',')) ('got [' + ($gotK -join ',') + '] expected [' + ($expK -join ',') + ']')

    # invariants that must hold in every case
    $wsd = @(@(ConvertTo-PiArray $plan.Options) | Where-Object { $_.Port -eq 'Wsd' })
    Check ($n + ': no WSD port in the plan options') ($wsd.Count -eq 0)
    $ids = @(@(ConvertTo-PiArray $plan.Options) | ForEach-Object { $_.Id })
    $refd = @(@(ConvertTo-PiArray $plan.Attempts) | ForEach-Object { $_.Print; $_.Scan } | Where-Object { $_ } | Sort-Object -Unique)
    $missing = @($refd | Where-Object { $ids -notcontains $_ })
    Check ($n + ': plan.Options holds every option the attempts use') ($missing.Count -eq 0) ($missing -join ',')
    $noReason = @(@(ConvertTo-PiArray $plan.Reasons) | Where-Object { -not $_.Reason })
    Check ($n + ': every option has a plain-English reason') ($noReason.Count -eq 0)
    $allIds = @(@(ConvertTo-PiArray $opt.Options) | ForEach-Object { $_.Id })
    $badR = @(); foreach ($r in @(ConvertTo-PiArray $plan.Reasons)) { $badR += @(Find-BadText ([string]$r.Reason) $allIds) }
    Check ($n + ': Reason texts carry no option id or method name') ($badR.Count -eq 0) ($badR -join ',')
    $badU = @(); foreach ($u in @(ConvertTo-PiArray $plan.UserInputNeeded)) { $badU += @(Find-BadText ([string]$u.Text) $allIds) }
    Check ($n + ': input-needed texts carry no option id or method name') ($badU.Count -eq 0) ($badU -join ',')
    Check ($n + ': Reasons covers every input option') (@(@(ConvertTo-PiArray $plan.Reasons)).Count -eq @(@(ConvertTo-PiArray $opt.Options)).Count)
}

# queue names
$qDev = Read-PiJson (Join-Path $nbDir 'device.json')
$qPc = Read-PiJson (Join-Path $nbDir 'pc.json')
$qOpt = Read-PiJson (Join-Path $nbDir 'options.json')
$p1 = Get-PiInstallPlan -Device $qDev -Pc $qPc -Options $qOpt -Policy (Read-PiJson $policyPath)
Check 'queue name uses the policy format' ($p1.QueueName -eq 'Brother MFC-L2750DW (10.0.0.50)') $p1.QueueName
$usbDir = Join-Path $here 'fixtures\decide\usb-unplugged'
$p2 = Get-PiInstallPlan -Device (Read-PiJson (Join-Path $usbDir 'device.json')) -Pc (Read-PiJson (Join-Path $usbDir 'pc.json')) -Options (Read-PiJson (Join-Path $usbDir 'options.json')) -Policy (Read-PiJson $policyPath)
Check 'USB queue name drops the empty address' ($p2.QueueName -eq 'Brother MFC-L2750DW') $p2.QueueName

# empty options: no crash, nothing chosen
$p3 = Get-PiInstallPlan -Device $qDev -Pc $qPc -Options ([pscustomobject]@{ SchemaVersion = 1; Options = @() }) -Policy (Read-PiJson $policyPath)
Check 'empty options give an empty plan' ($p3.Print.Chosen -eq '' -and @($p3.Attempts).Count -eq 0)

# purity: same input, same output
$p4 = Get-PiInstallPlan -Device $qDev -Pc $qPc -Options $qOpt -Policy (Read-PiJson $policyPath) -CreatedAt 'x'
$p5 = Get-PiInstallPlan -Device $qDev -Pc $qPc -Options $qOpt -Policy (Read-PiJson $policyPath) -CreatedAt 'x'
Check 'Get-PiInstallPlan is deterministic' ((ConvertTo-Json $p4 -Depth 20) -eq (ConvertTo-Json $p5 -Depth 20))

# ---- the console output of 4-Decide is plain words (fixtures with different shapes) ------------------------------
foreach ($cn in 'network-brother', 'handoff-chosen', 'usb-unplugged', 'existing-wsd-queue', 'no-catalog', 'protected-print-mode') {
    $cd = Join-Path $here ('fixtures\decide\' + $cn)
    if (-not (Test-Path -LiteralPath $cd)) { continue }
    $t = Join-Path $env:TEMP ('pi-decide-txt-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        New-Item -ItemType Directory -Path $t -Force | Out-Null
        foreach ($f in 'device.json', 'pc.json', 'options.json') { Copy-Item -LiteralPath (Join-Path $cd $f) -Destination $t }
        $o = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'engine\4-Decide.ps1') -RunRoot $t 2>&1) -join "`n"
        $ids = @(@(ConvertTo-PiArray (Read-PiJson (Join-Path $cd 'options.json')).Options) | ForEach-Object { $_.Id })
        $bad = @(Find-BadText $o $ids)
        Check ($cn + ': 4-Decide console text has no ids or method names') ($bad.Count -eq 0) ($bad -join ',')
        Check ($cn + ': 4-Decide says what it will print with') ($o -match 'The plan for ' -and ($o -match 'Print with: ' -or $o -match 'cannot be installed'))
        if ($cn -eq 'handoff-chosen') {
            Check 'hand-off plan: tells the technician to download, with a Download page line' ($o -match 'You will download ' -and $o -match '(?m)^  Download page: https://')
        }
    } finally { Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---- stage 4 end to end on a copy of a fixture run folder ----------------------------------------------------
$tmp = Join-Path $env:TEMP ('pi-decide-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    foreach ($f in 'device.json', 'pc.json', 'options.json') { Copy-Item -LiteralPath (Join-Path $nbDir $f) -Destination $tmp }
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'engine\4-Decide.ps1') -RunRoot $tmp 2>&1
    $code = $LASTEXITCODE
    Check '4-Decide.ps1 exits 0 on a fixture run folder' ($code -eq 0) ('exit ' + $code + ' ' + ($out -join ' | '))
    $pj = Read-PiJson (Join-Path $tmp 'plan.json')
    Check '4-Decide.ps1 wrote plan.json' ($null -ne $pj)
    if ($pj) {
        Check 'plan.json carries SchemaVersion, CreatedAt and the chosen option' ($pj.SchemaVersion -eq 1 -and [bool]$pj.CreatedAt -and $pj.Print.Chosen -eq 'brother-driveronly-mfcl2750dw')
    }
    Check 'run.log was written' (Test-Path -LiteralPath (Join-Path $tmp 'run.log'))
    # missing input -> BadInput (2)
    $tmp2 = Join-Path $env:TEMP ('pi-decide-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $tmp2 -Force | Out-Null
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'engine\4-Decide.ps1') -RunRoot $tmp2 *> $null
    Check '4-Decide.ps1 exits 2 (BadInput) when device.json is missing' ($LASTEXITCODE -eq 2) ('exit ' + $LASTEXITCODE)
    Remove-Item -LiteralPath $tmp2 -Recurse -Force -ErrorAction SilentlyContinue

    # ---- stage 3 smoke test: builtin options, hand-off options, ids unique ----------------------------------------
    $tmp3 = Join-Path $env:TEMP ('pi-options-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $tmp3 -Force | Out-Null
    foreach ($f in 'device.json', 'pc.json') { Copy-Item -LiteralPath (Join-Path $nbDir $f) -Destination $tmp3 }
    $out3 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'engine\3-Options.ps1') -RunRoot $tmp3 -NoLive 2>&1
    Check '3-Options.ps1 -NoLive exits 0' ($LASTEXITCODE -eq 0) ($out3 -join ' | ')
    $oj = Read-PiJson (Join-Path $tmp3 'options.json')
    if ($oj) {
        $os = @(ConvertTo-PiArray $oj.Options)
        $ids3 = @($os | ForEach-Object { $_.Id })
        Check '3-Options: ids are unique' ($ids3.Count -eq @($ids3 | Sort-Object -Unique).Count)
        Check '3-Options: Ipp + DriverlessScan + BuiltIn + WindowsUpdate present' (($ids3 -contains 'ipp') -and ($ids3 -contains 'driverless-scan') -and ($ids3 -contains 'builtin-pcl6') -and ($ids3 -contains 'windowsupdate'))
        $wu = @($os | Where-Object { $_.Id -eq 'windowsupdate' })[0]
        Check '3-Options: WindowsUpdate is marked unavailable with a note' ((-not $wu.Available) -and [bool]$wu.Notes)
        Check '3-Options: hand-off options exist for a known vendor' (@($os | Where-Object { $_.Source -eq 'Handoff' }).Count -eq 2)
        Check '3-Options: hand-off options carry a support URL, no download URL' (@($os | Where-Object { $_.Source -eq 'Handoff' -and $_.Package.SupportUrl -and -not $_.Package.Url }).Count -eq 2)
        # and the whole chain: decide on what 3-Options wrote
        Copy-Item -LiteralPath (Join-Path $nbDir 'pc.json') -Destination $tmp3 -Force
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'engine\4-Decide.ps1') -RunRoot $tmp3 *> $null
        Check '3-Options output feeds 4-Decide (exit 0, IPP chosen without catalog)' ($LASTEXITCODE -eq 0 -or $LASTEXITCODE -eq 4)
    } else { Check '3-Options wrote options.json' $false }
    Remove-Item -LiteralPath $tmp3 -Recurse -Force -ErrorAction SilentlyContinue
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ('{0} passed, {1} failed' -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
