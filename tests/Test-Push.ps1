# Test-Push.ps1 - tests for Push.Helpers.psm1, Push-Recipe.ps1 (validation paths), Export-Kit.ps1 and the
# Enable-PushAcceptance launcher. NO real WinRM, no remote session, no change to this PC's WinRM/TrustedHosts: every
# network call goes through Push.Helpers' command layer, and each test replaces ALL ops with in-memory fakes.
# Run with: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Test-Push.ps1
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$tool = Split-Path -Parent $here
$eng = Join-Path $tool 'engine'
Import-Module (Join-Path $eng 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $eng 'Push.Helpers.psm1') -Force -DisableNameChecking

$script:Pass = 0; $script:Fail = 0
function Check {
    param([bool]$Cond, [string]$Name)
    if ($Cond) { $script:Pass++; Write-Host ('PASS  ' + $Name) -ForegroundColor Green }
    else { $script:Fail++; Write-Host ('FAIL  ' + $Name) -ForegroundColor Red }
}
function Section { param([string]$T) Write-Host ''; Write-Host ('== ' + $T) -ForegroundColor Cyan }

$tmp = Join-Path $env:TEMP ('pi-test-push-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$secretText = 'S3cr3tPw-Zq81!'
$cred = New-Object System.Management.Automation.PSCredential('PCADMIN', (ConvertTo-SecureString $secretText -AsPlainText -Force))

# ---------------------------------------------------------------------------------------------
# fixtures: a run folder with recipe\ (recipe.json + two package files)
# ---------------------------------------------------------------------------------------------
function New-FixtureRecipe {
    param([string]$Name, [bool]$Pushable = $true, [string]$Notes = '', [object[]]$ExtraSteps = @())
    $run = Join-Path $tmp $Name
    $rd = Join-Path $run 'recipe'
    New-Item -ItemType Directory -Path (Join-Path $rd 'package\brother\x64') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $rd 'package\brother\x64\BR.INF'), "; fake inf`r`n")
    [IO.File]::WriteAllText((Join-Path $rd 'package\brother\x64\BR.CAT'), 'fake cat')
    $pf = @()
    foreach ($rel in @('package\brother\x64\BR.INF', 'package\brother\x64\BR.CAT')) {
        $pf += [ordered]@{ Path = $rel; Sha256 = (Get-PiPushHash (Join-Path $rd $rel)) }
    }
    $steps = @(
        [ordered]@{ Kind = 'StageInf'; Inf = 'package\brother\x64\BR.INF' },
        [ordered]@{ Kind = 'AddDriver'; Name = 'Brother Test series' },
        [ordered]@{ Kind = 'AddTcpIpPort'; Name = 'IP_10.0.0.50'; Address = '10.0.0.50'; Protocol = 'Raw'; PortNumber = 9100; SnmpEnabled = $false },
        [ordered]@{ Kind = 'AddPrinter'; Name = 'Brother Test (10.0.0.50)'; DriverName = 'Brother Test series'; PortName = 'IP_10.0.0.50' },
        [ordered]@{ Kind = 'UserDefault'; Queue = 'Brother Test (10.0.0.50)'; SetDefault = $true }) + @($ExtraSteps)
    $recipe = [ordered]@{ SchemaVersion = 1; ToolVersion = '2026-11-30.1'; CreatedOn = 'TECH-PC'; CreatedAt = '2026-11-30T12:00:00'
        Printer = [ordered]@{ Connection = 'Network'; Address = '10.0.0.50'; SharePath = ''; Vendor = 'brother'; Model = 'MFC-L2750DW'; QueueName = 'Brother Test (10.0.0.50)' }
        Requirements = [ordered]@{ Architecture = @('x64', 'ARM64', 'x86'); IppOnly = $true; NeedsReachable = ''; Interactive = $false }
        Pushable = $Pushable; PushNotes = $Notes; Steps = @($steps); PackageFiles = @($pf) }
    Write-PiJson -Path (Join-Path $rd 'recipe.json') -Object $recipe
    return $rd
}

# ---------------------------------------------------------------------------------------------
# fake network: ALL ops replaced; every call is recorded in order
# ---------------------------------------------------------------------------------------------
function New-FakeNet {
    param([hashtable]$Reach = @{}, [string]$Trusted = '', [hashtable]$CheckExit = @{}, [hashtable]$ApplyExit = @{}, [string[]]$SessionThrows = @(),
          [string[]]$CorruptHash = @(), [string[]]$CopyThrows = @(), [object[]]$Sweep = @(), $Credential = $cred, [bool]$CredNull = $false)
    $f = @{ Calls = New-Object Collections.ArrayList; Trusted = $Trusted; Copied = @{}; Sessions = New-Object Collections.ArrayList
        Applies = New-Object Collections.ArrayList; Checks = New-Object Collections.ArrayList; ArgDump = New-Object Collections.ArrayList
        SetValues = New-Object Collections.ArrayList; Removed = New-Object Collections.ArrayList }
    Clear-PiPushOverride
    Set-PiPushOverride 'GetCredential' ({ param($a) [void]$f.Calls.Add('GetCredential'); if ($CredNull) { return $null }; return $Credential }.GetNewClosure())
    Set-PiPushOverride 'TcpOpen' ({ param($a)
            [void]$f.Calls.Add('TcpOpen:' + $a.HostName + ':' + $a.Port)
            $m = 'Closed'; if ($Reach.ContainsKey($a.HostName)) { $m = $Reach[$a.HostName] }
            if ($a.Port -eq 5985) { return ($m -in @('Ready', 'PortOnly')) }
            return ($m -in @('Ready', 'PortOnly', 'WinRmOff'))
        }.GetNewClosure())
    Set-PiPushOverride 'WsmanOk' ({ param($a) [void]$f.Calls.Add('WsmanOk:' + $a.HostName); $m = 'Closed'; if ($Reach.ContainsKey($a.HostName)) { $m = $Reach[$a.HostName] }; return ($m -eq 'Ready') }.GetNewClosure())
    Set-PiPushOverride 'ResolveName' ({ param($a) [void]$f.Calls.Add('ResolveName:' + $a.Address); return ('PC-' + ($a.Address -split '\.')[-1]) }.GetNewClosure())
    Set-PiPushOverride 'SweepNetwork' ({ param($a) [void]$f.Calls.Add('SweepNetwork'); foreach ($s in $Sweep) { $s } }.GetNewClosure())
    Set-PiPushOverride 'GetTrustedHosts' ({ param($a) [void]$f.Calls.Add('GetTrustedHosts'); return [string]$f.Trusted }.GetNewClosure())
    Set-PiPushOverride 'SetTrustedHosts' ({ param($a) [void]$f.Calls.Add('SetTrustedHosts'); [void]$f.SetValues.Add([string]$a.Value); $f.Trusted = [string]$a.Value }.GetNewClosure())
    Set-PiPushOverride 'NewSession' ({ param($a)
            [void]$f.Calls.Add('NewSession:' + $a.Address)
            [void]$f.ArgDump.Add(($a.Credential -is [pscredential]))
            if ($SessionThrows -contains $a.Address) { throw ('cannot reach ' + $a.Address + ' (fake)') }
            $s = [pscustomobject]@{ Address = $a.Address }
            [void]$f.Sessions.Add($s); return $s
        }.GetNewClosure())
    Set-PiPushOverride 'RemoveSession' ({ param($a) [void]$f.Calls.Add('RemoveSession:' + $a.Session.Address); [void]$f.Removed.Add($a.Session.Address) }.GetNewClosure())
    Set-PiPushOverride 'RemotePrepare' ({ param($a) [void]$f.Calls.Add('RemotePrepare:' + $a.Session.Address) }.GetNewClosure())
    Set-PiPushOverride 'CopyFile' ({ param($a)
            [void]$f.Calls.Add('CopyFile:' + $a.Session.Address)
            if ($CopyThrows -contains $a.Session.Address -and $f.Copied.Count -ge 3) { throw 'copy failed (fake)' }
            $f.Copied[$a.Session.Address + '|' + $a.Remote] = $a.Local
        }.GetNewClosure())
    Set-PiPushOverride 'RemoteHash' ({ param($a)
            [void]$f.Calls.Add('RemoteHash:' + $a.Session.Address)
            foreach ($r in $a.Rels) {
                $key = $a.Session.Address + '|' + $a.Stage + '\' + $r
                $h = ''
                if ($f.Copied.ContainsKey($key)) { $h = Get-PiPushHash $f.Copied[$key] }
                if ($CorruptHash -contains $a.Session.Address -and $r -like 'recipe\*') { $h = 'deadbeef' }
                [pscustomobject]@{ Rel = $r; Sha256 = $h }
            }
        }.GetNewClosure())
    Set-PiPushOverride 'RemoteRun' ({ param($a)
            $ad = [string]$a.Session.Address
            if ($a.CheckOnly) {
                [void]$f.Calls.Add('RunCheck:' + $ad); [void]$f.Checks.Add($ad)
                $c = 0; if ($CheckExit.ContainsKey($ad)) { $c = [int]$CheckExit[$ad] }
                if ($c -eq 6) { return [pscustomobject]@{ ExitCode = 6; Lines = @('Printer: Brother X', 'This install cannot be used on this PC as it is:', '  - This PC is ARM64, but this install is made for x64.', 'This PC needs its own run of the installer. Nothing was changed.') } }
                return [pscustomobject]@{ ExitCode = $c; Lines = @('This install fits this PC.') }
            }
            [void]$f.Calls.Add('RunApply:' + $ad + ':answer=' + $a.Answer); [void]$f.Applies.Add([pscustomobject]@{ Address = $ad; Answer = [string]$a.Answer })
            $c = 0; if ($ApplyExit.ContainsKey($ad)) { $c = [int]$ApplyExit[$ad] }
            $lines = @('The printer is installed.', ('Install log folder (needed to undo this install later): C:\ProgramData\RIT-PrinterInstaller\Runs\PC-' + $ad + '-applied-20261130-120000'))
            if ($c -ne 0) { $lines = @('Stopped.', 'The printer could not be installed. access denied (fake)') }
            return [pscustomobject]@{ ExitCode = $c; Lines = @($lines) }
        }.GetNewClosure())
    return $f
}

function Invoke-Pushed {
    # Runs Invoke-PiPush in-process; returns @{ Res; Text; Net }.
    param($Net, [string]$RecipeDir, [string[]]$Targets = @(), [switch]$Scan, [string]$Answer = 'y', [string]$Stamp = '20261130-120000')
    $run = Split-Path -Parent $RecipeDir
    [void](Initialize-PiRun -RunRoot $run -Stage 'test')
    $approve = { [void]$Net.Calls.Add('APPROVE'); return $Answer }.GetNewClosure()
    $all = @(Invoke-PiPush -RecipeDir $RecipeDir -Targets $Targets -Scan:$Scan -ApprovePrompt $approve -Stamp $Stamp 6>&1)
    $res = @($all | Where-Object { $_ -isnot [Management.Automation.InformationRecord] })[-1]
    $text = (@($all | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData.Message }) -join "`n")
    return [pscustomobject]@{ Res = $res; Text = $text; Net = $Net }
}
function Count-Calls { param($Net, [string]$Prefix) return @($Net.Calls | Where-Object { $_ -like ($Prefix + '*') }).Count }

function Invoke-ChildPs {
    param([string]$File, [string[]]$Args2)
    $o = Join-Path $tmp ('o-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.txt')
    $e = $o + '.err'
    $al = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $File + '"')) + @($Args2)
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $al -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput $o -RedirectStandardError $e
    $t = ''; if (Test-Path -LiteralPath $o) { $t = [IO.File]::ReadAllText($o) }
    return [pscustomobject]@{ Code = $p.ExitCode; Text = $t }
}

try {
    # =========================================================================================
    Section 'module basics'
    $ops = @(Get-PiPushOpNames)
    Check ($ops.Count -ge 12) ('command layer has ' + $ops.Count + ' ops')
    $thrown = $false; try { Set-PiPushOverride 'NoSuchOp' { } } catch { $thrown = $true }
    Check $thrown 'overriding an unknown op is refused'
    $rt = @(Get-PiRuntimeFileList)
    Check ($rt.Count -eq 7 -and ($rt -contains 'engine\Apply-Recipe.ps1') -and ($rt -contains 'policy.json') -and ($rt -contains 'VERSION')) 'runtime file list: 7 files incl. Apply-Recipe, policy.json, VERSION'
    $allExist = $true; foreach ($r in $rt) { if (-not (Test-Path -LiteralPath (Join-Path $tool $r))) { $allExist = $false } }
    Check $allExist 'every runtime file exists in the tool'
    $imp = [IO.File]::ReadAllText((Join-Path $eng 'Install.Helpers.psm1'))
    Check ($imp -match "Import-Module \(Join-Path \`$PSScriptRoot '(\w|\.)+'\)" -and (@([regex]::Matches($imp, "Join-Path \`$PSScriptRoot '([\w\.\-]+)'") | ForEach-Object { $_.Groups[1].Value } | Where-Object { $rt -notcontains ('engine\' + $_) }).Count -eq 0)) 'Install.Helpers imports only modules that are in the runtime list'

    $p1 = Get-PiTrustedHostsPlan -Current '10.0.0.2' -Addresses @('10.0.0.3')
    Check ($p1.NewValue -eq '10.0.0.2,10.0.0.3') 'TrustedHosts plan: one existing entry is not glued to the new host'
    $p2 = Get-PiTrustedHostsPlan -Current '*' -Addresses @('10.0.0.3')
    Check ($p2.Needed.Count -eq 0) 'TrustedHosts plan: "*" needs nothing'
    $p3 = Get-PiTrustedHostsPlan -Current 'a, 10.0.0.3 ,b' -Addresses @('10.0.0.3', '10.0.0.4', '10.0.0.4')
    Check ($p3.Needed.Count -eq 1 -and $p3.NewValue -eq 'a,10.0.0.3,b,10.0.0.4') 'TrustedHosts plan: only missing hosts added, no duplicates'
    $p4 = Get-PiTrustedHostsPlan -Current '' -Addresses @('10.0.0.3')
    Check ($p4.NewValue -eq '10.0.0.3') 'TrustedHosts plan: empty list'
    $tl = @(Resolve-PiPushTargetList -Targets @('PC1, 10.0.0.5', 'pc1', '10.0.0.6;10.0.0.5'))
    Check ($tl.Count -eq 3) 'target list: split on commas/semicolons, de-duplicated (case-insensitive)'

    # =========================================================================================
    Section 'recipe validation'
    $rdOk = New-FixtureRecipe 'ok'
    $v = Test-PiRecipeFolder -RecipeDir $rdOk
    Check ($v.Ok -and $v.Pushable) 'intact recipe passes'
    $rdBad = New-FixtureRecipe 'badhash'
    [IO.File]::WriteAllText((Join-Path $rdBad 'package\brother\x64\BR.CAT'), 'tampered')
    $v = Test-PiRecipeFolder -RecipeDir $rdBad
    Check ((-not $v.Ok) -and ($v.Problems -join ' ') -match 'changed since it was recorded') 'changed package file is caught'
    $rdMiss = New-FixtureRecipe 'missingfile'
    Remove-Item -LiteralPath (Join-Path $rdMiss 'package\brother\x64\BR.INF')
    $v = Test-PiRecipeFolder -RecipeDir $rdMiss
    Check ((-not $v.Ok) -and ($v.Problems -join ' ') -match 'missing') 'missing package file is caught'
    $rdTrav = New-FixtureRecipe 'traverse'
    $j = Read-PiJson -Path (Join-Path $rdTrav 'recipe.json')
    $j.PackageFiles[0].Path = '..\..\evil.dll'
    Write-PiJson -Path (Join-Path $rdTrav 'recipe.json') -Object $j
    $v = Test-PiRecipeFolder -RecipeDir $rdTrav
    Check ((-not $v.Ok) -and ($v.Problems -join ' ') -match 'unsafe') 'a package path that escapes the recipe folder is refused'

    # =========================================================================================
    Section 'not pushable / refused: nothing is contacted'
    $rdNp = New-FixtureRecipe 'notpushable' -Pushable $false -Notes 'A USB printer is plugged into one PC; install it on each PC with the portable kit.'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' }
    $r = Invoke-Pushed -Net $net -RecipeDir $rdNp -Targets @('10.0.0.51')
    Check ($r.Res.ExitName -eq 'DoesNotFit') 'not pushable -> DoesNotFit'
    Check ($net.Calls.Count -eq 0) 'not pushable -> no network op was called at all'
    Check ($r.Text -match 'USB printer' -and $r.Text -match 'Export-Kit') 'not pushable -> prints PushNotes and points to Export-Kit'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' }
    $r = Invoke-Pushed -Net $net -RecipeDir $rdBad -Targets @('10.0.0.51')
    Check ($r.Res.ExitName -eq 'BadInput') 'hash mismatch -> refused (BadInput)'
    Check ($net.Calls.Count -eq 0) 'hash mismatch -> nothing contacted'
    $net = New-FakeNet
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk
    Check ($r.Res.ExitName -eq 'BadInput' -and $net.Calls.Count -eq 0) 'no -Targets and no -Scan -> BadInput, nothing contacted'
    $rdNone = Join-Path $tmp 'norecipe\recipe'; New-Item -ItemType Directory -Path $rdNone -Force | Out-Null
    $net = New-FakeNet
    $r = Invoke-Pushed -Net $net -RecipeDir $rdNone -Targets @('x')
    Check ($r.Res.ExitName -eq 'BadInput' -and $net.Calls.Count -eq 0) 'no recipe.json -> BadInput'

    # =========================================================================================
    Section 'READY filtering and the list'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready'; '10.0.0.52' = 'Closed'; '10.0.0.53' = 'WinRmOff'; '10.0.0.54' = 'PortOnly'; '10.0.0.55' = 'Ready' }
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51', '10.0.0.52', '10.0.0.53', '10.0.0.54') -Answer 'n'
    $rows = @(Read-PiJson -Path $r.Res.JsonPath | ForEach-Object { $_.Targets })
    $st = @{}; foreach ($x in $rows) { $st[[string]$x.Ip] = [string]$x.Status }
    Check ($st['10.0.0.51'] -eq 'Ready') 'READY = 5985 open + WSMan answers'
    Check ($st['10.0.0.52'] -eq 'Unreachable') 'nothing open -> Unreachable'
    Check ($st['10.0.0.53'] -eq 'WinRmOff') '445 open but 5985 closed -> WinRmOff'
    Check ($st['10.0.0.54'] -eq 'WinRmOff') '5985 open but WSMan silent -> WinRmOff'
    Check ($r.Text -match 'READY' -and $r.Text -match 'not reachable' -and $r.Text -match 'remote access is off - run Enable-PushAcceptance on that PC') 'list shows READY / not reachable / remote access is off - run Enable-PushAcceptance on that PC'
    Check ($r.Text -cnotmatch 'WinRmOff|Unreachable|DoesNotFit|sha256|Apply-Recipe') 'push list and messages hold no status enum values or internal names'
    $net = New-FakeNet -Reach @{ '10.0.0.52' = 'Closed' }
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.52')
    Check ($r.Res.ExitName -eq 'NeedsInput') 'no READY PC -> NeedsInput'
    Check ((Count-Calls $net 'APPROVE') -eq 0 -and (Count-Calls $net 'GetCredential') -eq 0 -and (Count-Calls $net 'NewSession') -eq 0) 'no READY PC -> no approval question, no credential, no session'

    # =========================================================================================
    Section 'ApprovePush declined'
    foreach ($ans in @('n', 'N', '', 'yes please', 'x')) {
        $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' }
        $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51') -Answer $ans
        $ok = ($r.Res.ExitName -eq 'Declined' -and (Count-Calls $net 'NewSession') -eq 0 -and (Count-Calls $net 'GetCredential') -eq 0 -and (Count-Calls $net 'SetTrustedHosts') -eq 0 -and (Count-Calls $net 'GetTrustedHosts') -eq 0 -and $net.Applies.Count -eq 0)
        Check $ok ('answer "' + $ans + '" -> Declined; no credential, no TrustedHosts, no session, no install')
    }
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' }
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51') -Answer 'n'
    $j = Read-PiJson -Path $r.Res.JsonPath
    Check (@($j.Targets)[0].Status -eq 'Ready') 'declined run still writes push json (status Ready = not pushed)'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' } -CredNull $true
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51')
    Check ($r.Res.ExitName -eq 'Declined' -and (Count-Calls $net 'NewSession') -eq 0) 'credential prompt cancelled -> Declined, no session'

    # =========================================================================================
    Section 'full push, happy path (two PCs, one at a time)'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready'; '10.0.0.52' = 'Ready' } -Trusted '10.0.0.2'
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51', '10.0.0.52')
    Check ($r.Res.ExitName -eq 'Ok') 'all READY PCs succeeded -> Ok'
    $seq = @($net.Calls | Where-Object { $_ -eq 'APPROVE' -or $_ -eq 'GetCredential' -or $_ -like 'SetTrustedHosts' -or $_ -like 'NewSession*' -or $_ -like 'RunApply*' -or $_ -like 'RunCheck*' })
    Check ($seq[0] -eq 'APPROVE' -and $seq[1] -eq 'GetCredential' -and $seq[2] -eq 'SetTrustedHosts' -and $seq[3] -like 'NewSession:10.0.0.51') 'order: ApprovePush, credential, TrustedHosts, then the first session'
    $idxApprove = $net.Calls.IndexOf('APPROVE')
    $firstApply = -1; for ($i = 0; $i -lt $net.Calls.Count; $i++) { if ($net.Calls[$i] -like 'RunApply*') { $firstApply = $i; break } }
    Check ($idxApprove -ge 0 -and $firstApply -gt $idxApprove) 'the first remote "y" comes after the approved ApprovePush'
    Check ($net.Applies.Count -eq 2 -and @($net.Applies | Where-Object { $_.Answer -eq 'y' }).Count -eq 2) 'exactly one "y" sent per target (two targets)'
    Check ((Count-Calls $net 'RunApply:10.0.0.51') -eq 1 -and (Count-Calls $net 'RunCheck:10.0.0.51') -eq 1) 'per target: one check-only run, one install run'
    $c1 = $net.Calls.IndexOf('RunCheck:10.0.0.51'); $a1 = $net.Calls.IndexOf('RunApply:10.0.0.51:answer=y')
    Check ($c1 -ge 0 -and $a1 -gt $c1) 'check-only runs before the install'
    $s2 = $net.Calls.IndexOf('NewSession:10.0.0.52'); $rm1 = $net.Calls.IndexOf('RemoveSession:10.0.0.51')
    Check ($rm1 -ge 0 -and $s2 -gt $rm1) 'installs one target at a time (first session closed before the second opens)'
    Check ($net.Removed.Count -eq 2) 'every session is removed'
    $nFiles = 7 + @(Get-PiRecipeFileList -RecipeDir $rdOk).Count
    Check ((Count-Calls $net 'CopyFile:10.0.0.51') -eq $nFiles) ('copies runtime (7) + recipe files = ' + $nFiles + ' per target')
    $remotes = @($net.Copied.Keys | Where-Object { $_ -like '10.0.0.51|*' } | ForEach-Object { ($_ -split '\|', 2)[1] })
    Check (@($remotes | Where-Object { $_ -notlike 'C:\ProgramData\RIT-PrinterInstaller\Push\20261130-120000\*' }).Count -eq 0) 'files land under C:\ProgramData\RIT-PrinterInstaller\Push\<stamp>\'
    Check (($remotes -contains 'C:\ProgramData\RIT-PrinterInstaller\Push\20261130-120000\engine\Apply-Recipe.ps1') -and ($remotes -contains 'C:\ProgramData\RIT-PrinterInstaller\Push\20261130-120000\recipe\recipe.json') -and ($remotes -contains 'C:\ProgramData\RIT-PrinterInstaller\Push\20261130-120000\policy.json')) 'layout on the target: engine\, recipe\, policy.json'
    Check ($net.SetValues.Count -eq 2 -and $net.SetValues[0] -eq '10.0.0.2,10.0.0.51,10.0.0.52' -and $net.SetValues[1] -eq '10.0.0.2') 'TrustedHosts: only needed hosts added to the one existing entry, original restored'
    Check ($net.Trusted -eq '10.0.0.2') 'TrustedHosts ends at its original value'
    Check (@($net.ArgDump | Where-Object { $_ -eq $true }).Count -eq 2) 'credential reaches New-PSSession as a PSCredential object'
    $j = Read-PiJson -Path $r.Res.JsonPath
    $t1 = @($j.Targets)[0]
    Check ((Split-Path -Parent $r.Res.JsonPath) -eq (Split-Path -Parent $rdOk) -and (Split-Path -Leaf $r.Res.JsonPath) -eq 'push-20261130-120000.json') 'push-<stamp>.json is written next to the recipe folder'
    Check ($t1.Status -eq 'Ok' -and $t1.ExitCode -eq 0 -and $t1.Ip -eq '10.0.0.51' -and $t1.RunFolder -like '*applied-20261130-120000' -and $t1.UndoCommand -match 'Undo\.ps1') 'push json: name, ip, status Ok, exit code, run folder, undo command'
    Check ($r.Text -match 'Summary' -and $r.Text -match '10\.0\.0\.52') 'summary table printed'

    # secrets
    $jsonText = [IO.File]::ReadAllText($r.Res.JsonPath)
    $logText = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $rdOk) 'run.log'))
    $argsText = ($net.Calls -join "`n")
    Check (($jsonText + $logText + $r.Text + $argsText) -notmatch [regex]::Escape($secretText)) 'password appears in no output, log, json or recorded call'
    Check (($jsonText + $logText + $r.Text) -notmatch 'PCADMIN') 'user name of the credential is not written either'

    # =========================================================================================
    Section 'TrustedHosts handling'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' } -Trusted '*'
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51')
    Check ($r.Res.ExitName -eq 'Ok' -and (Count-Calls $net 'SetTrustedHosts') -eq 0) 'TrustedHosts "*": never modified'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' } -Trusted '10.0.0.51'
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51')
    Check ($r.Res.ExitName -eq 'Ok' -and (Count-Calls $net 'SetTrustedHosts') -eq 0) 'host already trusted: not modified'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' } -Trusted ''
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51')
    Check ($net.SetValues.Count -eq 2 -and $net.SetValues[1] -eq '' -and $net.Trusted -eq '') 'empty TrustedHosts: set for the push, restored to empty'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready'; '10.0.0.52' = 'Ready' } -Trusted 'a,b' -SessionThrows @('10.0.0.51') -CopyThrows @('10.0.0.52')
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51', '10.0.0.52')
    Check ($net.Trusted -eq 'a,b') 'TrustedHosts restored even when every target throws'
    Check ($r.Res.ExitName -eq 'Error') 'targets that threw -> Error'
    $j = Read-PiJson -Path $r.Res.JsonPath
    Check (@($j.Targets | Where-Object { $_.Status -eq 'Failed' }).Count -eq 2) 'both throwing targets are recorded Failed with a message'
    Check ($net.Removed -contains '10.0.0.52') 'a session that broke mid-copy is still removed'
    Check ((Count-Calls $net 'RunApply') -eq 0) 'nothing was installed on targets that failed before the check'

    # =========================================================================================
    Section 'one bad PC does not stop the others'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready'; '10.0.0.52' = 'Ready'; '10.0.0.53' = 'Ready' } -SessionThrows @('10.0.0.51') -ApplyExit @{ '10.0.0.52' = 1 }
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51', '10.0.0.52', '10.0.0.53')
    $j = Read-PiJson -Path $r.Res.JsonPath
    $stt = @{}; foreach ($x in @($j.Targets)) { $stt[[string]$x.Ip] = $x }
    Check ($stt['10.0.0.51'].Status -eq 'Failed' -and $stt['10.0.0.52'].Status -eq 'Failed' -and $stt['10.0.0.53'].Status -eq 'Ok') 'first failed, second install failed, third still succeeded'
    Check ($r.Res.ExitName -eq 'Error') 'any failed target -> Error'
    Check ($stt['10.0.0.52'].ExitCode -eq 1 -and $stt['10.0.0.52'].Message -match 'access denied') 'failed install keeps its exit code and the last log line'
    Check (@($stt['10.0.0.52'].LogTail).Count -ge 1) 'log tail of the target is kept'

    # =========================================================================================
    Section 'target check says "needs its own run" (exit 6)'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready'; '10.0.0.52' = 'Ready' } -CheckExit @{ '10.0.0.51' = 6 }
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51', '10.0.0.52')
    $j = Read-PiJson -Path $r.Res.JsonPath
    $stt = @{}; foreach ($x in @($j.Targets)) { $stt[[string]$x.Ip] = $x }
    Check ($stt['10.0.0.51'].Status -eq 'DoesNotFit' -and $stt['10.0.0.51'].ExitCode -eq 6) 'check exit 6 -> status DoesNotFit'
    Check ($stt['10.0.0.51'].Message -match 'own run' -and $stt['10.0.0.51'].Message -match 'ARM64') 'message says needs its own run and why'
    Check (@($net.Applies | Where-Object { $_.Address -eq '10.0.0.51' }).Count -eq 0) 'nothing installed (no install run, no "y") on the PC that does not fit'
    Check (@($net.Applies | Where-Object { $_.Address -eq '10.0.0.52' }).Count -eq 1 -and $stt['10.0.0.52'].Status -eq 'Ok') 'the next PC is still installed'
    Check ($r.Res.ExitName -eq 'DoesNotFit') 'a PC that needs its own run (and no failures) -> exit DoesNotFit, not Error'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' } -CheckExit @{ '10.0.0.51' = 1 }
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51')
    Check ($r.Res.ExitName -eq 'Error' -and $net.Applies.Count -eq 0) 'check exit 1 -> Failed, no install'

    # =========================================================================================
    Section 'files verified on the far side'
    $net = New-FakeNet -Reach @{ '10.0.0.51' = 'Ready' } -CorruptHash @('10.0.0.51')
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.51')
    $j = Read-PiJson -Path $r.Res.JsonPath
    Check (@($j.Targets)[0].Status -eq 'Failed' -and @($j.Targets)[0].Message -match 'did not arrive intact') 'a file that arrives with a different sha256 -> Failed'
    Check ((Count-Calls $net 'RunCheck') -eq 0 -and (Count-Calls $net 'RunApply') -eq 0) 'no check and no install after a hash mismatch'

    # =========================================================================================
    Section 'scan'
    $net = New-FakeNet -Reach @{ '10.0.0.61' = 'Ready'; '10.0.0.62' = 'WinRmOff' } -Sweep @([pscustomobject]@{ Ip = '10.0.0.61'; Open5985 = $true; Open445 = $true }, [pscustomobject]@{ Ip = '10.0.0.62'; Open5985 = $false; Open445 = $true })
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Scan -Answer 'n'
    $j = Read-PiJson -Path $r.Res.JsonPath
    $stt = @{}; foreach ($x in @($j.Targets)) { $stt[[string]$x.Ip] = $x }
    Check ((Count-Calls $net 'SweepNetwork') -eq 1 -and $stt['10.0.0.61'].Status -eq 'Ready' -and $stt['10.0.0.61'].Name -eq 'PC-61') 'scan: found PC is READY and gets its name'
    Check ($stt['10.0.0.62'].Status -eq 'WinRmOff') 'scan: Windows PC with WinRM off is listed as such'
    $net = New-FakeNet -Reach @{ '10.0.0.61' = 'Ready' } -Sweep @([pscustomobject]@{ Ip = '10.0.0.61'; Open5985 = $true; Open445 = $true })
    $r = Invoke-Pushed -Net $net -RecipeDir $rdOk -Targets @('10.0.0.61') -Scan -Answer 'n'
    Check (@(Read-PiJson -Path $r.Res.JsonPath | ForEach-Object { $_.Targets }).Count -eq 1) 'a PC given by -Targets and found by -Scan is listed once'

    # =========================================================================================
    Section 'no "y" without an approved ApprovePush'
    $threw = $false; $net = New-FakeNet
    try { [void](Invoke-PiPushTarget -Target (New-Object psobject -Property @{ Name = 'x'; Address = '10.0.0.9'; StageDir = ''; Status = ''; Message = ''; ExitCode = $null; RunFolder = ''; UndoCommand = ''; LogTail = @() }) -Credential $cred -RecipeDir $rdOk -Stamp 's' -Approved $false) } catch { $threw = $true }
    Check ($threw -and $net.Calls.Count -eq 0) 'Invoke-PiPushTarget refuses to run without Approved and touches nothing'
    $src = [IO.File]::ReadAllText((Join-Path $eng 'Push.Helpers.psm1'))
    Check (([regex]::Matches($src, "Answer = 'y'")).Count -eq 1) 'the module sends "y" in exactly one place'
    $applySrc = [IO.File]::ReadAllText((Join-Path $eng 'Apply-Recipe.ps1'))
    $pblock = [regex]::Match($applySrc, '(?s)param\((.*?)\n\)').Groups[1].Value
    Check ($pblock -notmatch '(?i)\b(yes|force|auto|approve|confirm|assume|silent|unattended)') 'Apply-Recipe.ps1 has no auto-approve switch'
    Check ($applySrc -match [regex]::Escape("Install the printer from this recipe? [y/N] ")) 'Apply-Recipe.ps1 still asks ApplyRecipe'
    $pr = [IO.File]::ReadAllText((Join-Path $eng 'Push-Recipe.ps1'))
    Check ($pr -match [regex]::Escape("Push the printer to the PCs marked READY? [y/N] ")) 'Push-Recipe.ps1 carries the exact ApprovePush text'
    Check ($pr -notmatch '(?i)Get-Credential' -and $src -match "Get-Credential") 'credential is only requested through the command layer'
    Check ($src -notmatch '(?i)Export-Clixml|ConvertFrom-SecureString|Set-Content[^\r\n]*[Cc]red') 'credential is never serialised to disk'

    # =========================================================================================
    Section 'Push-Recipe.ps1 as a real process (validation paths only, no network)'
    $res = Invoke-ChildPs (Join-Path $eng 'Push-Recipe.ps1') @('-RecipeDir', ('"' + $rdNp + '"'), '-Targets', '10.0.0.51')
    Check ($res.Code -eq 6) 'not pushable recipe -> exit 6 (DoesNotFit)'
    Check ($res.Text -match 'Export-Kit') 'not pushable recipe -> says to use Export-Kit'
    $res = Invoke-ChildPs (Join-Path $eng 'Push-Recipe.ps1') @('-RecipeDir', ('"' + (Join-Path $tmp 'nope') + '"'))
    Check ($res.Code -eq 2) 'missing recipe folder -> exit 2'
    $res = Invoke-ChildPs (Join-Path $eng 'Push-Recipe.ps1') @('-RecipeDir', ('"' + $rdBad + '"'), '-Targets', '10.0.0.51')
    Check ($res.Code -eq 2) 'tampered package -> exit 2 (refused), before any target is contacted'
    $res = Invoke-ChildPs (Join-Path $eng 'Push-Recipe.ps1') @('-RecipeDir', ('"' + $rdOk + '"'))
    Check ($res.Code -eq 2) 'no targets and no -Scan -> exit 2'

    # =========================================================================================
    Section 'Export-Kit'
    $kitOut = Join-Path $tmp 'kit1'
    $res = Invoke-ChildPs (Join-Path $eng 'Export-Kit.ps1') @('-RecipeDir', ('"' + $rdOk + '"'), '-OutDir', ('"' + $kitOut + '"'), '-Zip')
    Check ($res.Code -eq 0) 'Export-Kit exits 0'
    foreach ($rel in @('Install-Printer.bat', 'README.txt', 'policy.json', 'VERSION', 'engine\PrinterInstaller.Common.psm1', 'engine\Recipe.psm1', 'engine\Install.Helpers.psm1', 'engine\Apply-Recipe.ps1', 'engine\Undo.ps1', 'recipe\recipe.json', 'recipe\package\brother\x64\BR.INF', 'recipe\package\brother\x64\BR.CAT')) {
        Check (Test-Path -LiteralPath (Join-Path $kitOut $rel)) ('kit contains ' + $rel)
    }
    Check (Test-Path -LiteralPath ($kitOut + '.zip')) '-Zip creates <kit>.zip'
    Check (-not (Test-Path -LiteralPath (Join-Path $kitOut 'engine\Push-Recipe.ps1')) -and -not (Test-Path -LiteralPath (Join-Path $kitOut 'engine\Decide.psm1'))) 'kit carries only the minimal runtime'
    $kv = Test-PiRecipeFolder -RecipeDir (Join-Path $kitOut 'recipe')
    Check $kv.Ok 'the recipe inside the kit passes its sha256 check'
    $bat = [IO.File]::ReadAllBytes((Join-Path $kitOut 'Install-Printer.bat'))
    $lone = 0
    for ($i = 0; $i -lt $bat.Length; $i++) { if ($bat[$i] -eq 10 -and ($i -eq 0 -or $bat[$i - 1] -ne 13)) { $lone++ } elseif ($bat[$i] -eq 13 -and ($i + 1 -ge $bat.Length -or $bat[$i + 1] -ne 10)) { $lone++ } }
    Check ($lone -eq 0) 'Install-Printer.bat is CRLF'
    $nonAscii = @($bat | Where-Object { $_ -gt 127 }).Count
    Check ($nonAscii -eq 0) 'Install-Printer.bat is ASCII'
    $batText = [Text.Encoding]::ASCII.GetString($bat)
    Check ($batText -match 'set "HERE=%~dp0"') 'bat captures its folder paren-safe: set "HERE=%~dp0"'
    Check ($batText -match [regex]::Escape('-File "%HERE%engine\Apply-Recipe.ps1" -RecipeDir "%HERE%recipe" -LogDir "%ProgramData%\RIT-PrinterInstaller\Runs"')) 'bat runs Apply-Recipe.ps1 with -RecipeDir and -LogDir ...\Runs'
    Check ($batText -match 'fltmc' -and $batText -match '-Verb RunAs' -and @([regex]::Matches($batText, '-Verb RunAs')).Count -eq 1) 'bat asks for administrator once (one UAC prompt)'
    Check ($batText -match '(?m)^pause\r?$' -and $batText -match 'Undo\.ps1' -and $batText -match 'Run folder') 'bat pauses and prints the run folder and the Undo command'
    Check (@($batText -split "`r`n" | Where-Object { $_ -match '\($' }).Count -eq 0) 'bat has no ( ) blocks (a ")" in a path cannot break it)'
    $rm = [IO.File]::ReadAllText((Join-Path $kitOut 'README.txt'))
    Check ($rm -match 'Undo' -and $rm -match 'UNDO' -and $rm -match 'Install-Printer\.bat' -and $rm -match 'brother MFC-L2750DW' -and $rm -match '10\.0\.0\.50') 'README: names the printer, how to start it, how to undo'
    Check ($rm -notmatch '[^\x00-\x7F]') 'README is ASCII'
    # the kit's own runtime must be enough to run the check (proves the minimal file list is complete)
    $chk = Invoke-ChildPs (Join-Path $kitOut 'engine\Apply-Recipe.ps1') @('-RecipeDir', ('"' + (Join-Path $kitOut 'recipe') + '"'), '-CheckOnly', '-LogDir', ('"' + (Join-Path $tmp 'kitlogs') + '"'))
    Check ($chk.Code -eq 0) ('kit runtime runs Apply-Recipe -CheckOnly from the kit folder (exit ' + $chk.Code + ')')
    $res = Invoke-ChildPs (Join-Path $eng 'Export-Kit.ps1') @('-RecipeDir', ('"' + $rdOk + '"'), '-OutDir', ('"' + $kitOut + '"'))
    Check ($res.Code -eq 1) 'a non-empty output folder is refused (exit 1)'
    $res = Invoke-ChildPs (Join-Path $eng 'Export-Kit.ps1') @('-RecipeDir', ('"' + $rdBad + '"'))
    Check ($res.Code -eq 2) 'tampered recipe -> no kit (exit 2)'
    $res = Invoke-ChildPs (Join-Path $eng 'Export-Kit.ps1') @('-RecipeDir', ('"' + (Join-Path $tmp 'nope') + '"'))
    Check ($res.Code -eq 2) 'missing recipe -> exit 2'
    # default out dir
    $res = Invoke-ChildPs (Join-Path $eng 'Export-Kit.ps1') @('-RecipeDir', ('"' + $rdOk + '"'))
    $defKits = @(Get-ChildItem -LiteralPath (Split-Path -Parent $rdOk) -Directory | Where-Object { $_.Name -like 'kit-brother-mfc-l2750dw-*' })
    Check ($res.Code -eq 0 -and $defKits.Count -eq 1) 'default output: kit-<printer slug>-<stamp> next to the recipe folder'
    # non-pushable (USB + interactive installer) still exports, README says what the person does
    $rdUsb = New-FixtureRecipe 'usbrecipe' -Pushable $false -Notes 'USB' -ExtraSteps @([ordered]@{ Kind = 'WaitUsbDevice'; Vendor = 'brother'; Model = 'X'; TimeoutSec = 600 }, [ordered]@{ Kind = 'RunInstaller'; File = 'package\brother\x64\BR.INF'; Args = ''; Interactive = $true })
    $kitUsb = Join-Path $tmp 'kitusb'
    $res = Invoke-ChildPs (Join-Path $eng 'Export-Kit.ps1') @('-RecipeDir', ('"' + $rdUsb + '"'), '-OutDir', ('"' + $kitUsb + '"'))
    Check ($res.Code -eq 0) 'a recipe that cannot be pushed live still exports a kit'
    $rm2 = [IO.File]::ReadAllText((Join-Path $kitUsb 'README.txt'))
    Check ($rm2 -match 'USB cable' -and $rm2 -match 'own window' -and $rm2 -match 'You will be asked') 'README of a USB/interactive kit says what the person will be asked to do'

    # =========================================================================================
    Section 'Enable-PushAcceptance launcher'
    $eb = [IO.File]::ReadAllBytes((Join-Path $tool 'Enable-PushAcceptance.bat'))
    $lone = 0
    for ($i = 0; $i -lt $eb.Length; $i++) { if ($eb[$i] -eq 10 -and ($i -eq 0 -or $eb[$i - 1] -ne 13)) { $lone++ } }
    $ebt = [Text.Encoding]::ASCII.GetString($eb)
    Check ($lone -eq 0) 'Enable-PushAcceptance.bat is CRLF'
    Check ($ebt -match 'dir /b /o-n "%HERE%Enable-PushAcceptance\.v\*\.ps1"' -and $ebt -match 'set "HERE=%~dp0"') 'launcher picks the newest Enable-PushAcceptance.v*.ps1 (paren-safe)'
    $vf = @(Get-ChildItem -LiteralPath $tool -Filter 'Enable-PushAcceptance.v*.ps1')
    Check ($vf.Count -eq 1 -and $vf[0].Name -match '^Enable-PushAcceptance\.v\d{4}-\d{2}-\d{2}\.\d+\.ps1$') 'one dated Enable-PushAcceptance.v<date>.<n>.ps1 next to the launcher'
    $evt = [IO.File]::ReadAllText($vf[0].FullName)
    Check ($evt -match 'LocalAccountTokenFilterPolicy' -and $evt -match 'Enable-PSRemoting' -and $evt -match 'RIT-PrinterInstaller') 'script enables WinRM + token policy and logs under RIT-PrinterInstaller'
}
finally {
    Clear-PiPushOverride
    try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ''
Write-Host ('{0} passed, {1} failed' -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
if ($script:Fail -gt 0) { exit 1 }
exit 0
