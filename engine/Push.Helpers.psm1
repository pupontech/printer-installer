# Push.Helpers.psm1 - everything Push-Recipe.ps1 and Export-Kit.ps1 do, as functions, so tests can run them without a
# network. Every call that touches another PC or the network goes through ONE small command layer (Invoke-PiPushOp);
# tests replace single ops with Set-PiPushOverride. There is no environment switch: production uses the real ops.
# Pattern copied from student-times-gui\Set-StudentTimes (parallel port sweep, READY = 5985 open + Test-WSMan, push by
# IP, credential in memory only, Ensure-TrustedHost with its one-entry-list fix) and Update-StudentTimesGui (copy over
# a PSSession, verify the hash on the far side).
# PowerShell 5.1, pure ASCII, no BOM.
Set-StrictMode -Version 2.0

Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -DisableNameChecking

$script:PushStageBase = 'C:\ProgramData\RIT-PrinterInstaller\Push'
$script:PushRunsDir = 'C:\ProgramData\RIT-PrinterInstaller\Runs'
$script:PushOverride = @{}
$script:PushDefault = @{}

# What a target (or a kit) needs to run Apply-Recipe and Undo: relative to the tool root.
$script:RuntimeFiles = @('engine\PrinterInstaller.Common.psm1', 'engine\Recipe.psm1', 'engine\Install.Helpers.psm1',
    'engine\Apply-Recipe.ps1', 'engine\Undo.ps1', 'policy.json', 'VERSION')

# ---------------------------------------------------------------------------------------------
# Command layer
# ---------------------------------------------------------------------------------------------
function Set-PiPushOverride {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][scriptblock]$Script)
    if (-not $script:PushDefault.ContainsKey($Name)) { throw "Unknown push op: $Name" }
    $script:PushOverride[$Name] = $Script
}
function Clear-PiPushOverride { $script:PushOverride = @{} }
function Get-PiPushOpNames { return @($script:PushDefault.Keys | Sort-Object) }

function Invoke-PiPushOp {
    param([Parameter(Mandatory = $true)][string]$Name, [hashtable]$Arg = @{})
    if ($script:PushOverride.ContainsKey($Name)) { return (& $script:PushOverride[$Name] $Arg) }
    if (-not $script:PushDefault.ContainsKey($Name)) { throw "Unknown push op: $Name" }
    return (& $script:PushDefault[$Name] $Arg)
}

# The one credential question. Returns a PSCredential or $null (cancelled). Held in memory only.
$script:PushDefault['GetCredential'] = {
    param($a)
    try { return (Get-Credential -Message ([string]$a.Message)) } catch { return $null }
}
$script:PushDefault['TcpOpen'] = { param($a) return (Test-PiTcpPort -HostName ([string]$a.HostName) -Port ([int]$a.Port) -TimeoutMs ([int]$a.TimeoutMs)) }
$script:PushDefault['WsmanOk'] = {
    param($a)
    try { $null = Test-WSMan -ComputerName ([string]$a.HostName) -ErrorAction Stop; return $true } catch { return $false }
}
$script:PushDefault['ResolveName'] = {
    param($a)
    try {
        $h = [Net.Dns]::GetHostEntry([string]$a.Address).HostName
        $n = ($h -split '\.')[0]
        $ip = $null
        if ($n -and -not [Net.IPAddress]::TryParse($n, [ref]$ip)) { return $n }
    } catch { }
    return ''
}
# Parallel sweep of this PC's local /24 networks (runspace pool). Rows: Ip, Open5985, Open445. Own addresses left out.
$script:PushDefault['SweepNetwork'] = {
    param($a)
    $own = @(); $nets = @()
    foreach ($ipo in @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
        $s = [string]$ipo.IPAddress
        if (-not $s -or $s -match '^(127\.|169\.254\.)') { continue }
        $own += $s
        $p = (($s -split '\.')[0..2]) -join '.'
        if ($nets -notcontains $p) { $nets += $p }
    }
    $worker = {
        param($ip)
        function Test-One($h, $p) {
            $c = New-Object System.Net.Sockets.TcpClient
            try { $iar = $c.BeginConnect($h, $p, $null, $null); return [bool]($iar.AsyncWaitHandle.WaitOne(700, $false) -and $c.Connected) }
            catch { return $false } finally { $c.Close() }
        }
        $o = Test-One $ip 5985
        $w = $false
        if (-not $o) { $w = Test-One $ip 445 }
        [pscustomobject]@{ Ip = $ip; Open5985 = $o; Open445 = ($o -or $w) }
    }
    $pool = [runspacefactory]::CreateRunspacePool(1, 64)
    $pool.Open()
    $jobs = @()
    try {
        foreach ($net in $nets) {
            for ($i = 1; $i -le 254; $i++) {
                $ip = '{0}.{1}' -f $net, $i
                if ($own -contains $ip) { continue }
                $ps = [powershell]::Create()
                $ps.RunspacePool = $pool
                [void]$ps.AddScript($worker.ToString()).AddArgument($ip)
                $jobs += [pscustomobject]@{ Ps = $ps; Handle = $ps.BeginInvoke() }
            }
        }
        foreach ($j in $jobs) {
            try { foreach ($r in @($j.Ps.EndInvoke($j.Handle))) { if ($r.Open5985 -or $r.Open445) { $r } } } catch { }
            $j.Ps.Dispose()
        }
    } finally { $pool.Close(); $pool.Dispose() }
}
$script:PushDefault['GetTrustedHosts'] = {
    param($a)
    $v = (Get-Item -Path WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value
    if ($null -eq $v) { return '' }
    return [string]$v
}
$script:PushDefault['SetTrustedHosts'] = { param($a) Set-Item -Path WSMan:\localhost\Client\TrustedHosts -Value ([string]$a.Value) -Force }
$script:PushDefault['NewSession'] = { param($a) return (New-PSSession -ComputerName ([string]$a.Address) -Credential $a.Credential -ErrorAction Stop) }
$script:PushDefault['RemoveSession'] = { param($a) Remove-PSSession -Session $a.Session -ErrorAction SilentlyContinue }
$script:PushDefault['RemotePrepare'] = {
    param($a)
    Invoke-Command -Session $a.Session -ErrorAction Stop -ScriptBlock {
        param($dirs)
        foreach ($d in $dirs) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
    } -ArgumentList (, @($a.Dirs))
}
$script:PushDefault['CopyFile'] = { param($a) Copy-Item -LiteralPath ([string]$a.Local) -Destination ([string]$a.Remote) -ToSession $a.Session -Force -ErrorAction Stop }
$script:PushDefault['RemoteHash'] = {
    param($a)
    Invoke-Command -Session $a.Session -ErrorAction Stop -ScriptBlock {
        param($stage, $rels)
        foreach ($r in $rels) {
            $p = Join-Path $stage $r
            $h = ''
            if (Test-Path -LiteralPath $p) { $h = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() }
            [pscustomobject]@{ Rel = $r; Sha256 = $h }
        }
    } -ArgumentList $a.Stage, (, @($a.Rels))
}

# Runs Apply-Recipe.ps1 in a child powershell.exe ON THE TARGET with its stdin/stdout redirected. A remote session has
# no console, so Apply-Recipe's one question (ApplyRecipe) can only be answered through stdin. The caller sends an
# Answer ONLY after the technician approved this exact recipe for this exact target list (see Invoke-PiPushTarget).
$script:RemoteRunBlock = {
    param($ScriptPath, $RecipeDir, $LogDir, $CheckOnly, $Answer)
    $ErrorActionPreference = 'Stop'
    $argText = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -RecipeDir "{1}" -LogDir "{2}"' -f $ScriptPath, $RecipeDir, $LogDir
    if ($CheckOnly) { $argText += ' -CheckOnly' }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = $argText
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    if ($Answer) { $p.StandardInput.WriteLine([string]$Answer) }
    $p.StandardInput.Close()
    $out = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    $err = ''
    try { $err = [string]$errTask.Result } catch { }
    $lines = @((($out + "`n" + $err) -split "`r?`n") | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ })
    [pscustomobject]@{ ExitCode = [int]$p.ExitCode; Lines = @($lines) }
}
$script:PushDefault['RemoteRun'] = {
    param($a)
    Invoke-Command -Session $a.Session -ErrorAction Stop -ScriptBlock $script:RemoteRunBlock `
        -ArgumentList $a.ScriptPath, $a.RecipeDir, $a.LogDir, ([bool]$a.CheckOnly), ([string]$a.Answer)
}

# ---------------------------------------------------------------------------------------------
# Files
# ---------------------------------------------------------------------------------------------
function Get-PiPushHash {
    param([Parameter(Mandatory = $true)][string]$Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead($Path)
    try { return (([BitConverter]::ToString($sha.ComputeHash($fs))) -replace '-', '').ToLowerInvariant() }
    finally { $fs.Dispose(); $sha.Dispose() }
}

function Get-PiRuntimeFileList {
    # Relative paths (to the tool root) of the minimal runtime. Throws when one is missing.
    param([string]$ToolRoot = (Get-PiToolRoot))
    foreach ($rel in $script:RuntimeFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $ToolRoot $rel))) { throw ('runtime file missing: ' + $rel) }
        $rel
    }
}

function Get-PiRecipeFileList {
    # Every file under the recipe folder, relative to it. Emits one by one; call as @(...).
    param([Parameter(Mandatory = $true)][string]$RecipeDir)
    $base = (Resolve-Path -LiteralPath $RecipeDir).ProviderPath.TrimEnd('\')
    foreach ($f in @(Get-ChildItem -LiteralPath $base -Recurse -File | Sort-Object FullName)) {
        $f.FullName.Substring($base.Length + 1)
    }
}

function Test-PiRecipeFolder {
    # Reads recipe.json and checks every PackageFiles sha256. Returns Ok, Recipe, Pushable, PushNotes, Problems[].
    param([Parameter(Mandatory = $true)][string]$RecipeDir)
    $r = [pscustomobject]@{ Ok = $false; Recipe = $null; Pushable = $false; PushNotes = ''; Problems = @() }
    $problems = @()
    $recipe = Read-PiJson -Path (Join-Path $RecipeDir 'recipe.json')
    if ($null -eq $recipe) { $r.Problems = @('The install description is missing or not valid.'); return $r }
    $r.Recipe = $recipe
    $r.Pushable = [bool](Get-PiProp $recipe 'Pushable' $false)
    $r.PushNotes = [string](Get-PiProp $recipe 'PushNotes' '')
    $base = (Resolve-Path -LiteralPath $RecipeDir).ProviderPath.TrimEnd('\')
    foreach ($f in @(ConvertTo-PiArray (Get-PiProp $recipe 'PackageFiles'))) {
        $rel = [string](Get-PiProp $f 'Path' '')
        if (-not $rel -or $rel -match '(^|[\\/])\.\.([\\/]|$)' -or [IO.Path]::IsPathRooted($rel)) { $problems += ('A driver file has an unsafe path: ' + $rel); continue }
        $p = Join-Path $base $rel
        if (-not (Test-Path -LiteralPath $p)) { $problems += ('A driver file is missing: ' + $rel); continue }
        if ((Get-PiPushHash $p) -ne ([string](Get-PiProp $f 'Sha256' '')).ToLowerInvariant()) { $problems += ('A driver file has changed since it was recorded: ' + $rel) }
    }
    $r.Problems = @($problems)
    $r.Ok = ($problems.Count -eq 0)
    return $r
}

function Get-PiPushFileSet {
    # The files that go to a target (or into a kit): runtime + the whole recipe folder. Rel is relative to the stage root.
    param([Parameter(Mandatory = $true)][string]$RecipeDir, [string]$ToolRoot = (Get-PiToolRoot))
    $base = (Resolve-Path -LiteralPath $RecipeDir).ProviderPath.TrimEnd('\')
    foreach ($rel in @(Get-PiRuntimeFileList -ToolRoot $ToolRoot)) {
        [pscustomobject]@{ Rel = $rel; Local = (Join-Path $ToolRoot $rel) }
    }
    foreach ($rel in @(Get-PiRecipeFileList -RecipeDir $base)) {
        [pscustomobject]@{ Rel = ('recipe\' + $rel); Local = (Join-Path $base $rel) }
    }
}

# ---------------------------------------------------------------------------------------------
# Targets and readiness
# ---------------------------------------------------------------------------------------------
function Resolve-PiPushTargetList {
    # -Targets can come as an array or as one "a,b" string (the window passes a string). Names or IPs, unique.
    param([string[]]$Targets = @())
    $seen = @{}
    foreach ($t in @($Targets)) {
        foreach ($x in ([string]$t -split '[,;\s]+')) {
            $x = $x.Trim()
            if (-not $x) { continue }
            if ($seen.ContainsKey($x.ToLowerInvariant())) { continue }
            $seen[$x.ToLowerInvariant()] = $true
            [pscustomobject]@{ Name = $x; Address = $x }
        }
    }
}

function New-PiPushTarget {
    param([string]$Name, [string]$Address, [string]$Status = 'Unreachable', [string]$Detail = '')
    return [pscustomobject]@{ Name = $Name; Address = $Address; Status = $Status; Detail = $Detail; ExitCode = $null
        Message = ''; RunFolder = ''; StageDir = ''; UndoCommand = ''; LogTail = @() }
}

function Get-PiPushReadiness {
    # READY = port 5985 open AND Test-WSMan answers. Port closed but 445/135 open = Windows PC with WinRM off.
    param([object[]]$Targets = @())
    foreach ($t in @($Targets)) {
        $addr = [string]$t.Address
        $x = New-PiPushTarget -Name ([string]$t.Name) -Address $addr
        if ([bool](Invoke-PiPushOp 'TcpOpen' @{ HostName = $addr; Port = 5985; TimeoutMs = 2000 })) {
            if ([bool](Invoke-PiPushOp 'WsmanOk' @{ HostName = $addr })) { $x.Status = 'Ready'; $x.Detail = 'WinRM answered' }
            else { $x.Status = 'WinRmOff'; $x.Detail = 'port 5985 is open but WinRM did not answer' }
        } elseif ([bool](Invoke-PiPushOp 'TcpOpen' @{ HostName = $addr; Port = 445; TimeoutMs = 2000 }) -or [bool](Invoke-PiPushOp 'TcpOpen' @{ HostName = $addr; Port = 135; TimeoutMs = 2000 })) {
            $x.Status = 'WinRmOff'; $x.Detail = 'a Windows PC, but WinRM is off'
        } else { $x.Status = 'Unreachable'; $x.Detail = 'did not answer' }
        $x
    }
}

function Find-PiScanTargets {
    # Sweep the local /24s, then name the PCs. Printers and routers have neither 5985 nor 445 open and drop out.
    $rows = @(Invoke-PiPushOp 'SweepNetwork' @{})
    foreach ($r in $rows) {
        $ip = [string]$r.Ip
        $name = [string](Invoke-PiPushOp 'ResolveName' @{ Address = $ip })
        if (-not $name) { $name = $ip }
        [pscustomobject]@{ Name = $name; Address = $ip }
    }
}

function Get-PiPushStatusText {
    param([string]$Status)
    switch ($Status) {
        'Ready' { return 'READY' }
        'Unreachable' { return 'not reachable' }
        'WinRmOff' { return 'remote access is off - run Enable-PushAcceptance on that PC' }
        default { return $Status }
    }
}

function Get-PiTrustedHostsPlan {
    # Adds only the addresses that are missing. @() matters: one existing entry would collapse to a plain string and
    # += would glue the new host onto it ("10.0.0.2" + "10.0.0.3" = "10.0.0.210.0.0.3").
    param([string]$Current = '', [string[]]$Addresses = @())
    $list = @()
    if ($Current) { $list = @($Current -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    $needed = @()
    if ($list -notcontains '*') {
        foreach ($ad in @($Addresses)) {
            if (($list -inotcontains $ad) -and ($needed -inotcontains $ad)) { $needed += $ad }
        }
    }
    return [pscustomobject]@{ Needed = @($needed); NewValue = ((@($list) + @($needed)) -join ',') }
}

# ---------------------------------------------------------------------------------------------
# One target
# ---------------------------------------------------------------------------------------------
function Invoke-PiPushTarget {
    # Copies the runtime + recipe, verifies the hashes on the far side, runs the check, then the install.
    # -Approved must be $true: it is set only after the technician answered y to ApprovePush for this target list.
    # Never throws; returns the target object with Status Ok / Failed / DoesNotFit filled in.
    param([Parameter(Mandatory = $true)]$Target, [Parameter(Mandatory = $true)]$Credential,
          [Parameter(Mandatory = $true)][string]$RecipeDir, [Parameter(Mandatory = $true)][string]$Stamp,
          [Parameter(Mandatory = $true)][bool]$Approved, [string]$ToolRoot = (Get-PiToolRoot))
    if (-not $Approved) { throw 'Invoke-PiPushTarget called without an approved ApprovePush' }
    $addr = [string]$Target.Address
    $stage = $script:PushStageBase + '\' + $Stamp
    $Target.StageDir = $stage
    $session = $null
    try {
        $files = @(Get-PiPushFileSet -RecipeDir $RecipeDir -ToolRoot $ToolRoot)
        Write-PiLog ('{0}: connecting...' -f $Target.Name) -Show
        $session = Invoke-PiPushOp 'NewSession' @{ Address = $addr; Credential = $Credential }
        if ($null -eq $session) { throw 'could not connect to that PC' }

        $dirs = @()
        foreach ($f in $files) {
            $d = Split-Path -Parent ($stage + '\' + $f.Rel)
            if ($dirs -notcontains $d) { $dirs += $d }
        }
        [void](Invoke-PiPushOp 'RemotePrepare' @{ Session = $session; Dirs = @($dirs) })
        Write-PiLog ('{0}: copying {1} files to {2}' -f $Target.Name, $files.Count, $stage)
        Write-PiLog ('{0}: copying the installer files...' -f $Target.Name) -Show
        foreach ($f in $files) {
            [void](Invoke-PiPushOp 'CopyFile' @{ Session = $session; Local = $f.Local; Remote = ($stage + '\' + $f.Rel) })
        }
        $far = @{}
        foreach ($h in @(Invoke-PiPushOp 'RemoteHash' @{ Session = $session; Stage = $stage; Rels = @($files | ForEach-Object { $_.Rel }) })) {
            $far[[string]$h.Rel] = ([string]$h.Sha256).ToLowerInvariant()
        }
        foreach ($f in $files) {
            $want = Get-PiPushHash $f.Local
            $got = ''
            if ($far.ContainsKey($f.Rel)) { $got = $far[$f.Rel] }
            if ($got -ne $want) { throw ('{0} did not arrive intact on the other PC. Nothing was installed there.' -f $f.Rel) }
        }
        Write-PiLog ('{0}: files copied and checked.' -f $Target.Name) -Level Ok -Show

        $applyPath = $stage + '\engine\Apply-Recipe.ps1'
        $remoteRecipe = $stage + '\recipe'
        $undo = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}\engine\Undo.ps1" -RunRoot "<run folder>"' -f $stage

        # 1. check only: changes nothing on the target. Exit 6 = this PC needs its own run.
        $chk = Invoke-PiPushOp 'RemoteRun' @{ Session = $session; ScriptPath = $applyPath; RecipeDir = $remoteRecipe
            LogDir = $script:PushRunsDir; CheckOnly = $true; Answer = '' }
        $chkLines = @(ConvertTo-PiArray (Get-PiProp $chk 'Lines'))
        $chkCode = [int](Get-PiProp $chk 'ExitCode' 1)
        if ($chkCode -eq 6) {
            $why = @($chkLines | Where-Object { $_ -match '^\s*-\s' } | ForEach-Object { $_.Trim() })
            $Target.Status = 'DoesNotFit'; $Target.ExitCode = 6
            $Target.Message = ('This PC needs its own run of the installer. Nothing was changed there. ' + ($why -join '; ')).Trim()
            $Target.LogTail = @($chkLines | Select-Object -Last 8)
            Write-PiLog ('{0}: {1}' -f $Target.Name, $Target.Message) -Level Warn -Show
            return $Target
        }
        if ($chkCode -ne 0) {
            $Target.Status = 'Failed'; $Target.ExitCode = $chkCode
            Write-PiLog ('{0}: check exit code {1}' -f $Target.Name, $chkCode)
            $Target.Message = 'The check on that PC failed. Nothing was installed there.'
            $Target.LogTail = @($chkLines | Select-Object -Last 8)
            Write-PiLog ('{0}: {1}' -f $Target.Name, $Target.Message) -Level Error -Show
            return $Target
        }

        # 2. the install. Apply-Recipe asks ApplyRecipe ("Install the printer from this recipe? [y/N] ") and a remote
        # session has no console, so the answer goes in through the child process's stdin. That is allowed ONLY because
        # the technician already approved this exact recipe for this exact target list through ApprovePush ($Approved
        # is checked above). Apply-Recipe itself has no auto-approve switch and keeps asking when run by hand.
        Write-PiLog ('{0}: installing...' -f $Target.Name) -Show
        $run = Invoke-PiPushOp 'RemoteRun' @{ Session = $session; ScriptPath = $applyPath; RecipeDir = $remoteRecipe
            LogDir = $script:PushRunsDir; CheckOnly = $false; Answer = 'y' }
        $lines = @(ConvertTo-PiArray (Get-PiProp $run 'Lines'))
        $code = [int](Get-PiProp $run 'ExitCode' 1)
        $Target.ExitCode = $code
        $Target.LogTail = @($lines | Select-Object -Last 8)
        foreach ($l in $lines) {
            $m = [regex]::Match([string]$l, 'Install log folder \(needed to undo this install later\):\s*(.+)$')
            if ($m.Success) { $Target.RunFolder = $m.Groups[1].Value.Trim() }
        }
        if ($Target.RunFolder) { $undo = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}\engine\Undo.ps1" -RunRoot "{1}"' -f $stage, $Target.RunFolder }
        $Target.UndoCommand = $undo
        if ($code -eq 0) {
            $Target.Status = 'Ok'
            $Target.Message = 'Installed. It becomes the default printer the next time someone signs in there.'
            Write-PiLog ('{0}: installed.' -f $Target.Name) -Level Ok -Show
        } else {
            $Target.Status = 'Failed'
            $last = ''
            if ($Target.LogTail.Count -gt 0) { $last = [string]$Target.LogTail[$Target.LogTail.Count - 1] }
            Write-PiLog ('{0}: Apply-Recipe exit code {1}' -f $Target.Name, $code)
            $Target.Message = ('The install failed on that PC. {0}' -f $last).Trim()
            Write-PiLog ('{0}: {1}' -f $Target.Name, $Target.Message) -Level Error -Show
        }
    } catch {
        $Target.Status = 'Failed'
        $Target.Message = ($_.Exception.Message -replace '\s+', ' ')
        Write-PiLog ('{0}: could not finish: {1}' -f $Target.Name, $Target.Message) -Level Error -Show
    } finally {
        if ($null -ne $session) { try { [void](Invoke-PiPushOp 'RemoveSession' @{ Session = $session }) } catch { } }
    }
    return $Target
}

# ---------------------------------------------------------------------------------------------
# The whole push
# ---------------------------------------------------------------------------------------------
function Save-PiPushJson {
    param([string]$RecipeDir, [string]$Stamp, $Recipe, [object[]]$Targets, [string]$ExitName)
    $full = (Resolve-Path -LiteralPath $RecipeDir).ProviderPath.TrimEnd('\')
    $dir = Split-Path -Parent $full
    $path = Join-Path $dir ('push-{0}.json' -f $Stamp)
    $pr = Get-PiProp $Recipe 'Printer'
    $rows = @()
    foreach ($t in @($Targets)) {
        $rows += [ordered]@{ Name = [string]$t.Name; Ip = [string]$t.Address; Status = [string]$t.Status; ExitCode = $t.ExitCode
            Message = $(if ($t.Message) { [string]$t.Message } else { [string]$t.Detail }); RunFolder = [string]$t.RunFolder
            StageDir = [string]$t.StageDir; UndoCommand = [string]$t.UndoCommand; LogTail = @($t.LogTail) }
    }
    Write-PiJson -Path $path -Object ([ordered]@{ SchemaVersion = 1; Stamp = $Stamp; CreatedOn = $env:COMPUTERNAME; ExitName = $ExitName
            Printer = [ordered]@{ Vendor = [string](Get-PiProp $pr 'Vendor' ''); Model = [string](Get-PiProp $pr 'Model' ''); Address = [string](Get-PiProp $pr 'Address' '') }
            Targets = @($rows) })
    return $path
}

function Invoke-PiPush {
    # Returns @{ ExitName; Message; JsonPath; Targets[] }. Prints through Write-PiLog -Show; never calls exit.
    # -ApprovePrompt is the script block that asks ApprovePush and returns the answer (Push-Recipe.ps1 owns the text).
    param([Parameter(Mandatory = $true)][string]$RecipeDir, [string[]]$Targets = @(), [switch]$Scan,
          [Parameter(Mandatory = $true)][scriptblock]$ApprovePrompt, [string]$Stamp = '', [string]$ToolRoot = (Get-PiToolRoot))
    if (-not $Stamp) { $Stamp = Get-Date -Format 'yyyyMMdd-HHmmss' }
    $done = { param($name, $msg, $path, $targets) return [pscustomobject]@{ ExitName = $name; Message = $msg; JsonPath = $path; Targets = @($targets) } }

    $v = Test-PiRecipeFolder -RecipeDir $RecipeDir
    if ($null -eq $v.Recipe) { return (& $done 'BadInput' ('The install folder does not hold a usable install description: ' + $RecipeDir) '' @()) }
    if (-not $v.Pushable) {
        Write-PiLog 'This install cannot be pushed to other PCs from here.' -Level Warn -Show
        if ($v.PushNotes) { Write-PiLog ('  ' + $v.PushNotes) -Level Warn -Show }
        Write-PiLog 'Make a portable kit instead (Export-Kit.ps1) and run it on each PC.' -Level Warn -Show
        return (& $done 'DoesNotFit' 'This install cannot be pushed. Make a portable kit instead.' '' @())
    }
    if (-not $v.Ok) {
        foreach ($p in $v.Problems) { Write-PiLog ('  - ' + $p) -Level Error -Show }
        return (& $done 'BadInput' 'The driver files are not intact, so nothing was sent.' '' @())
    }
    $recipe = $v.Recipe

    $cands = @(Resolve-PiPushTargetList -Targets $Targets)
    if ($Scan) {
        Write-PiLog 'Looking for Windows PCs on the local networks...' -Show
        foreach ($c in @(Find-PiScanTargets)) {
            if (@($cands | Where-Object { $_.Address -ieq $c.Address }).Count -eq 0) { $cands += $c }
        }
    }
    if ($cands.Count -eq 0) { return (& $done 'BadInput' 'No other PCs were chosen. Give their names or IP addresses, or let the tool search the network.' '' @()) }

    $rows = @(Get-PiPushReadiness -Targets $cands)
    $order = @{ Ready = 0; WinRmOff = 1; Unreachable = 2 }
    $rows = @($rows | Sort-Object @{ Expression = { $order[[string]$_.Status] } }, Address)
    Write-PiLog 'Other PCs found:' -Show
    foreach ($t in $rows) {
        $label = (Get-PiPushStatusText $t.Status)
        $who = $t.Address
        if ($t.Name -and $t.Name -ine $t.Address) { $who = '{0}  ({1})' -f $t.Address, $t.Name }
        Write-PiLog ('  {0,-42} {1}' -f $label, $who) -Show
    }
    $ready = @($rows | Where-Object { $_.Status -eq 'Ready' })
    if ($ready.Count -eq 0) {
        $p = Save-PiPushJson -RecipeDir $RecipeDir -Stamp $Stamp -Recipe $recipe -Targets $rows -ExitName 'NeedsInput'
        return (& $done 'NeedsInput' 'No PC is ready. On each PC you want to use, run Enable-PushAcceptance.bat once, then try again.' $p $rows)
    }

    # ApprovePush: the one approval that covers this recipe and the READY list above. Without a y nothing else happens.
    $ans = [string](@(& $ApprovePrompt) | Select-Object -Last 1)
    if ($ans.Trim() -ine 'y') {
        $p = Save-PiPushJson -RecipeDir $RecipeDir -Stamp $Stamp -Recipe $recipe -Targets $rows -ExitName 'Declined'
        return (& $done 'Declined' 'Not approved. Nothing was sent.' $p $rows)
    }
    $approved = $true

    $cred = Invoke-PiPushOp 'GetCredential' @{ Message = 'Administrator login for the other PCs (kept in memory only, never saved)' }
    if ($null -eq $cred) {
        $p = Save-PiPushJson -RecipeDir $RecipeDir -Stamp $Stamp -Recipe $recipe -Targets $rows -ExitName 'Declined'
        return (& $done 'Declined' 'No login was given. Nothing was sent.' $p $rows)
    }

    # TrustedHosts: add only the needed addresses; put the original value back at the end, whatever happens.
    $orig = [string](Invoke-PiPushOp 'GetTrustedHosts' @{})
    $plan = Get-PiTrustedHostsPlan -Current $orig -Addresses @($ready | ForEach-Object { $_.Address })
    $changed = $false
    try {
        $setOk = $true
        if ($plan.Needed.Count -gt 0) {
            try {
                Invoke-PiPushOp 'SetTrustedHosts' @{ Value = $plan.NewValue }
                $changed = $true
                Write-PiLog ('TrustedHosts: added {0}' -f ($plan.Needed -join ', '))
                Write-PiLog ('Allowing this PC to connect to {0} for now (put back at the end).' -f ($plan.Needed -join ', ')) -Show
            } catch {
                $setOk = $false
                foreach ($t in $ready) { $t.Status = 'Failed'; $t.Message = 'Could not update TrustedHosts: ' + ($_.Exception.Message -replace '\s+', ' ') }
                Write-PiLog 'Could not allow connections to the other PCs. Start the installer as administrator.' -Level Error -Show
            }
        }
        if ($setOk) {
            foreach ($t in $ready) {
                try { [void](Invoke-PiPushTarget -Target $t -Credential $cred -RecipeDir $RecipeDir -Stamp $Stamp -Approved $approved -ToolRoot $ToolRoot) }
                catch { $t.Status = 'Failed'; $t.Message = ($_.Exception.Message -replace '\s+', ' ') }
            }
        }
    } finally {
        if ($changed) {
            try { Invoke-PiPushOp 'SetTrustedHosts' @{ Value = $orig }; Write-PiLog 'The connection permissions were put back as they were.' -Show }
            catch { Write-PiLog ('Could not put the connection permissions (TrustedHosts) back. The original value was: "{0}"' -f $orig) -Level Error -Show }
        }
    }

    $failed = @($ready | Where-Object { $_.Status -eq 'Failed' })
    $nofit = @($ready | Where-Object { $_.Status -eq 'DoesNotFit' })
    $okc = @($ready | Where-Object { $_.Status -eq 'Ok' })
    $exitName = 'Ok'; $msg = ('Installed on {0} PC(s).' -f $okc.Count)
    if ($nofit.Count -gt 0) { $exitName = 'DoesNotFit'; $msg = ('{0} PC(s) need their own run of the installer (nothing was changed there). Installed on {1}.' -f $nofit.Count, $okc.Count) }
    if ($failed.Count -gt 0) { $exitName = 'Error'; $msg = ('It failed on {0} PC(s). Installed on {1}; {2} need their own run of the installer.' -f $failed.Count, $okc.Count, $nofit.Count) }

    Write-PiLog '' -Show
    Write-PiLog 'Summary:' -Show
    foreach ($t in $rows) {
        $text = $t.Message; if (-not $text) { $text = $t.Detail }
        $word = switch ([string]$t.Status) { 'Ok' { 'installed' } 'Failed' { 'FAILED' } 'DoesNotFit' { 'needs own run' } 'Ready' { 'not tried' } 'WinRmOff' { 'remote access off' } 'Unreachable' { 'not reachable' } default { [string]$t.Status } }
        Write-PiLog ('  {0,-14} {1,-18} {2}' -f $t.Address, $word, $text) -Show
        if ($t.UndoCommand) { Write-PiLog ('      To undo it there, run: ' + $t.UndoCommand) -Show }
    }
    $path = Save-PiPushJson -RecipeDir $RecipeDir -Stamp $Stamp -Recipe $recipe -Targets $rows -ExitName $exitName
    Write-PiLog ('The push report is saved here: ' + $path) -Show
    return (& $done $exitName $msg $path $rows)
}

# ---------------------------------------------------------------------------------------------
# Portable kit
# ---------------------------------------------------------------------------------------------
function Get-PiKitBatText {
    # CRLF, pure ASCII, no parentheses blocks (a path with a ")" in it cannot break it), one UAC prompt.
    $L = @(
        '@echo off',
        'rem Printer Installer kit - installs the printer described by the recipe folder next to this file.',
        'rem One administrator prompt. Everything is logged and can be undone, see README.txt.',
        'setlocal EnableExtensions',
        'set "HERE=%~dp0"',
        '',
        'fltmc >nul 2>&1',
        'if errorlevel 1 goto :elevate',
        'goto :run',
        '',
        ':elevate',
        'set "SELF=%~f0"',
        'powershell.exe -NoProfile -Command "Start-Process -FilePath $env:SELF -Verb RunAs"',
        'exit /b 0',
        '',
        ':run',
        'echo.',
        'echo Printer Installer kit',
        'echo.',
        'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%HERE%engine\Apply-Recipe.ps1" -RecipeDir "%HERE%recipe" -LogDir "%ProgramData%\RIT-PrinterInstaller\Runs"',
        'set "RC=%errorlevel%"',
        'echo.',
        'set "MSG=The install did not finish (code %RC%). Read the messages above."',
        'if "%RC%"=="0" set "MSG=Done. The printer is installed."',
        'if "%RC%"=="3" set "MSG=Nothing was installed because the answer was not y."',
        'if "%RC%"=="6" set "MSG=This PC does not fit this kit. Nothing was changed. This PC needs its own install."',
        'echo %MSG%',
        'set "RUN="',
        'for /f "delims=" %%D in (''dir /b /ad /o-d "%ProgramData%\RIT-PrinterInstaller\Runs\%COMPUTERNAME%-applied-*" 2^>nul'') do if not defined RUN set "RUN=%ProgramData%\RIT-PrinterInstaller\Runs\%%D"',
        'if not defined RUN goto :end',
        'echo.',
        'echo Run folder: %RUN%',
        'echo To undo this install, run this command:',
        'echo   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%HERE%engine\Undo.ps1" -RunRoot "%RUN%"',
        '',
        ':end',
        'echo.',
        'pause',
        'exit /b %RC%'
    )
    return (($L -join "`r`n") + "`r`n")
}

function Get-PiKitStepText {
    param($Step)
    $k = [string](Get-PiProp $Step 'Kind' '')
    switch ($k) {
        'StageInf' { return 'Adds the printer driver files to Windows.' }
        'AddDriver' { return ('Installs the printer driver "{0}".' -f (Get-PiProp $Step 'Name' '')) }
        'AddTcpIpPort' { return ('Sets up the connection to the printer at {0}.' -f (Get-PiProp $Step 'Address' '')) }
        'AddIppPrinter' { return ('Adds the printer with Windows built-in driverless printing at {0}.' -f (Get-PiProp $Step 'Uri' '')) }
        'AddPrinter' { return ('Adds the printer "{0}".' -f (Get-PiProp $Step 'Name' '')) }
        'AddConnection' { return ('Connects this PC to the shared printer {0}.' -f (Get-PiProp $Step 'Path' '')) }
        'RunInstaller' {
            if ([bool](Get-PiProp $Step 'Interactive' $false)) { return "Starts the manufacturer's installer. Its own window opens: click through it (Next, Accept, Finish)." }
            return "Runs the manufacturer's installer quietly (no window)."
        }
        'WaitUsbDevice' { return 'Waits for the printer on a USB cable. You will be asked to plug the cable in and turn the printer on, then press Enter.' }
        'Configure' { return 'Sets the paper size and other printer settings.' }
        'UserDefault' { return 'Makes it the default printer for the signed-in user (at the next sign-in if nobody is signed in).' }
        default { return 'One more setup step.' }
    }
}

function Get-PiKitReadmeText {
    param([Parameter(Mandatory = $true)]$Recipe)
    $pr = Get-PiProp $Recipe 'Printer'
    $name = Get-PiPrinterText $pr
    if ($name -eq 'The printer') { $name = 'a printer' }
    $steps = @(ConvertTo-PiArray (Get-PiProp $Recipe 'Steps'))
    $L = New-Object Collections.Generic.List[string]
    $L.Add('Printer Installer kit: ' + $name)
    $L.Add('')
    $L.Add(('Made on {0} on {1} with Printer Installer {2}.' -f (Get-PiProp $Recipe 'CreatedOn' 'a technician PC'), (Get-PiProp $Recipe 'CreatedAt' ''), (Get-PiProp $Recipe 'ToolVersion' '')))
    $L.Add('')
    $L.Add('What this does')
    $L.Add('This kit installs the same printer that was already installed and tested on another PC.')
    $L.Add('On this PC it will:')
    foreach ($s in $steps) { $L.Add('  - ' + (Get-PiKitStepText $s)) }
    $L.Add('Nothing that was already on this PC is removed.')
    $L.Add('')
    $L.Add('How to use it')
    $L.Add('1. Copy the whole kit folder to this PC (or run it from a USB drive).')
    $L.Add('2. Double-click Install-Printer.bat and answer Yes to the Windows administrator prompt.')
    $L.Add('3. When it asks "Install the printer from this recipe? [y/N]", type y and press Enter.')
    $L.Add('4. Wait for "Done". The window stays open so you can read the result.')
    $hasUsb = @($steps | Where-Object { [string](Get-PiProp $_ 'Kind' '') -eq 'WaitUsbDevice' }).Count -gt 0
    $hasInt = @($steps | Where-Object { [string](Get-PiProp $_ 'Kind' '') -eq 'RunInstaller' -and [bool](Get-PiProp $_ 'Interactive' $false) }).Count -gt 0
    if ($hasUsb -or $hasInt) {
        $L.Add('')
        $L.Add('You will be asked to do something')
        if ($hasUsb) { $L.Add('  - Plug the printer in by USB cable and turn it on when the window asks, then press Enter.') }
        if ($hasInt) { $L.Add("  - The manufacturer's installer opens its own window. Click through it until it finishes.") }
    }
    $L.Add('')
    $L.Add('If it says the kit does not fit')
    $L.Add('The kit checks this PC first (32-bit, 64-bit or ARM, Windows protected print mode, whether the printer answers).')
    $L.Add('If it does not fit it changes nothing and says why. Then this PC needs its own install.')
    $L.Add('')
    $L.Add('How to undo')
    $L.Add('At the end the window shows a "Run folder" and a ready-made Undo command. To undo later:')
    $L.Add('  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<kit folder>\engine\Undo.ps1" -RunRoot "<run folder>"')
    $L.Add('Run folders are under C:\ProgramData\RIT-PrinterInstaller\Runs, named <PC name>-applied-<date>.')
    $L.Add('Undo lists what this install created and asks you to type UNDO. It removes only what this install added.')
    $L.Add('')
    $L.Add('Log')
    $L.Add('Everything is written to the log file (run.log) inside the run folder.')
    return (($L.ToArray() -join "`r`n") + "`r`n")
}

function New-PiKit {
    # Builds the portable kit folder. Returns @{ KitDir; ZipPath }. Throws on a bad recipe.
    param([Parameter(Mandatory = $true)][string]$RecipeDir, [string]$OutDir = '', [switch]$Zip, [string]$ToolRoot = (Get-PiToolRoot), [string]$Stamp = '')
    if (-not $Stamp) { $Stamp = Get-Date -Format 'yyyyMMdd-HHmmss' }
    $RecipeDir = (Resolve-Path -LiteralPath $RecipeDir).ProviderPath.TrimEnd('\')
    $v = Test-PiRecipeFolder -RecipeDir $RecipeDir
    if ($null -eq $v.Recipe) { throw 'The install description is missing or not valid.' }
    if (-not $v.Ok) { throw ('The driver files are not intact: ' + ($v.Problems -join '; ')) }
    $pr = Get-PiProp $v.Recipe 'Printer'
    $slug = (('{0}-{1}' -f (Get-PiProp $pr 'Vendor' ''), (Get-PiProp $pr 'Model' '')).ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $slug) { $slug = 'printer' }
    if (-not $OutDir) { $OutDir = Join-Path (Split-Path -Parent $RecipeDir) ('kit-{0}-{1}' -f $slug, $Stamp) }
    if (Test-Path -LiteralPath $OutDir) {
        if (@(Get-ChildItem -LiteralPath $OutDir -Force).Count -gt 0) { throw ('The output folder is not empty: ' + $OutDir) }
    } else { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
    $OutDir = (Resolve-Path -LiteralPath $OutDir).ProviderPath.TrimEnd('\')

    foreach ($f in @(Get-PiPushFileSet -RecipeDir $RecipeDir -ToolRoot $ToolRoot)) {
        $dest = Join-Path $OutDir $f.Rel
        $dd = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $dd)) { New-Item -ItemType Directory -Path $dd -Force | Out-Null }
        Copy-Item -LiteralPath $f.Local -Destination $dest -Force
        if ((Get-PiPushHash $f.Local) -ne (Get-PiPushHash $dest)) { throw ('copy differs from the source: ' + $f.Rel) }
    }
    [IO.File]::WriteAllText((Join-Path $OutDir 'Install-Printer.bat'), (Get-PiKitBatText), (New-Object Text.UTF8Encoding $false))
    [IO.File]::WriteAllText((Join-Path $OutDir 'README.txt'), (Get-PiKitReadmeText -Recipe $v.Recipe), (New-Object Text.UTF8Encoding $false))
    $kv = Test-PiRecipeFolder -RecipeDir (Join-Path $OutDir 'recipe')
    if (-not $kv.Ok) { throw ('the kit copy of the recipe failed its check: ' + ($kv.Problems -join '; ')) }

    $zipPath = ''
    if ($Zip) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zipPath = $OutDir + '.zip'
        if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
        [IO.Compression.ZipFile]::CreateFromDirectory($OutDir, $zipPath, [IO.Compression.CompressionLevel]::Optimal, $true)
    }
    return [pscustomobject]@{ KitDir = $OutDir; ZipPath = $zipPath }
}

Export-ModuleMember -Function Set-PiPushOverride, Clear-PiPushOverride, Get-PiPushOpNames, Invoke-PiPushOp, Get-PiPushHash,
    Get-PiRuntimeFileList, Get-PiRecipeFileList, Test-PiRecipeFolder, Get-PiPushFileSet, Resolve-PiPushTargetList,
    Get-PiPushReadiness, Find-PiScanTargets, Get-PiPushStatusText, Get-PiTrustedHostsPlan, Invoke-PiPushTarget, Invoke-PiPush,
    Get-PiKitBatText, Get-PiKitStepText, Get-PiKitReadmeText, New-PiKit
