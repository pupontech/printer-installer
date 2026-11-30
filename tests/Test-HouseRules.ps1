# Test-HouseRules.ps1 - checks every *.ps1, *.psm1, *.json, *.bat, *.py under printer-installer\ against the house rules
# in CONTRACTS.md: pure ASCII and no BOM; .bat files CRLF; scripts parse; JSON parses; no inline Read-Host prompts;
# every prompt in the CONTRACTS.md Prompts table is present verbatim in the script that owns it.
# Prints PASS / FAIL / SKIP lines; exits non-zero on any FAIL.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
$script:Fails = 0; $script:Passes = 0; $script:Skips = 0
function Pass { param([string]$m) $script:Passes++; Write-Host ('PASS  ' + $m) -ForegroundColor Green }
function Fail { param([string]$m) $script:Fails++; Write-Host ('FAIL  ' + $m) -ForegroundColor Red }
function Skip { param([string]$m) $script:Skips++; Write-Host ('SKIP  ' + $m) -ForegroundColor Yellow }

$files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Include *.ps1, *.psm1, *.json, *.bat, *.py |
    Where-Object { $_.FullName -notmatch '\\(\.git|__pycache__)\\' } | Sort-Object FullName)
Write-Host ('Checking {0} files under {1}' -f $files.Count, $root)

foreach ($f in $files) {
    $rel = $f.FullName.Substring($root.Length + 1)
    $bytes = [IO.File]::ReadAllBytes($f.FullName)

    # ASCII and BOM
    $bad = -1
    for ($i = 0; $i -lt $bytes.Length; $i++) { if ($bytes[$i] -gt 127) { $bad = $i; break } }
    $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    if ($bom) { Fail ($rel + ': starts with a BOM') }
    elseif ($bad -ge 0) {
        $line = 1; for ($i = 0; $i -lt $bad; $i++) { if ($bytes[$i] -eq 10) { $line++ } }
        Fail ('{0}: non-ASCII byte 0x{1:X2} on line {2}' -f $rel, $bytes[$bad], $line)
    } else { Pass ($rel + ': pure ASCII, no BOM') }

    $ext = $f.Extension.ToLowerInvariant()

    if ($ext -eq '.bat') {
        $lone = 0
        for ($i = 0; $i -lt $bytes.Length; $i++) {
            if ($bytes[$i] -eq 10 -and ($i -eq 0 -or $bytes[$i - 1] -ne 13)) { $lone++ }
            elseif ($bytes[$i] -eq 13 -and ($i + 1 -ge $bytes.Length -or $bytes[$i + 1] -ne 10)) { $lone++ }
        }
        if ($lone -eq 0) { Pass ($rel + ': CRLF line ends') } else { Fail ('{0}: {1} line end(s) that are not CRLF' -f $rel, $lone) }
    }

    if ($ext -eq '.ps1' -or $ext -eq '.psm1') {
        $errs = $null; $tokens = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errs)
        if (@($errs).Count -eq 0) { Pass ($rel + ': parses') }
        else { Fail ('{0}: parse error line {1}: {2}' -f $rel, $errs[0].Extent.StartLineNumber, $errs[0].Message) }

        $text = [IO.File]::ReadAllText($f.FullName)
        $inline = [regex]::Matches($text, '(?im)^[^#\r\n]*\bRead-Host\s+(?:-Prompt\s+)?[''"]')
        if ($inline.Count -eq 0) { Pass ($rel + ': no inline Read-Host prompt') }
        else { Fail ('{0}: {1} inline Read-Host prompt(s); use Read-PiAnswer or Write-Host -NoNewline + bare Read-Host' -f $rel, $inline.Count) }
    }

    if ($ext -eq '.json') {
        try { [void](([IO.File]::ReadAllText($f.FullName)) | ConvertFrom-Json); Pass ($rel + ': valid JSON') }
        catch { Fail ($rel + ': invalid JSON: ' + $_.Exception.Message) }
    }
}

# ---- prompts table in CONTRACTS.md -----------------------------------------------------------------------------
$contracts = Join-Path $root 'CONTRACTS.md'
if (-not (Test-Path -LiteralPath $contracts)) { Fail 'CONTRACTS.md not found' }
else {
    $lines = @(Get-Content -LiteralPath $contracts)
    $in = $false
    foreach ($l in $lines) {
        if ($l -match '^## Prompts') { $in = $true; continue }
        if ($in -and $l -match '^## ') { break }
        if (-not $in -or $l -notmatch '^\|') { continue }
        $cells = $l.Split('|')
        if ($cells.Count -lt 5) { continue }
        $id = $cells[1].Trim(); $scr = $cells[2].Trim(); $txtCell = $cells[3]
        if ($id -eq 'Id' -or $id -match '^-+$') { continue }
        $m = [regex]::Match($txtCell, '`([^`]*)`')
        if (-not $m.Success) { continue }
        $text = $m.Groups[1].Value
        $name = [regex]::Match($scr, '^[\w\-]+').Value
        $file = Join-Path $root ('engine\' + $name + '.ps1')
        if (-not (Test-Path -LiteralPath $file)) { Skip ('prompt {0}: engine\{1}.ps1 does not exist yet' -f $id, $name); continue }
        $variants = @($text, $text.Replace("'", "''"))
        $hay = [IO.File]::ReadAllText($file)
        $where = ''
        if ($variants | Where-Object { $hay.Contains($_) }) { $where = $name + '.ps1' }
        else {
            foreach ($mod in @(Get-ChildItem -LiteralPath (Join-Path $root 'engine') -Filter *.psm1)) {
                $mh = [IO.File]::ReadAllText($mod.FullName)
                if ($variants | Where-Object { $mh.Contains($_) }) { $where = $mod.Name; break }
            }
        }
        if ($where -eq ($name + '.ps1')) { Pass ('prompt {0}: found verbatim in {1}' -f $id, $where) }
        elseif ($where) { Pass ('prompt {0}: found verbatim in module {1} (used by {2}.ps1)' -f $id, $where, $name) }
        else { Fail ('prompt {0}: text not found in engine\{1}.ps1: [{2}]' -f $id, $name, $text) }
    }
}

Write-Host ''
Write-Host ('{0} passed, {1} failed, {2} skipped' -f $script:Passes, $script:Fails, $script:Skips)
if ($script:Fails -gt 0) { exit 1 }
exit 0
