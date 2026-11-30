<#
.SYNOPSIS
  Makes THIS PC accept a printer push (Printer Installer, Push-Recipe.ps1) from the technician's PC.
  Runnable with no screen (Splashtop Command Prompt / PowerShell, or any admin prompt). Safe to run again.
  Copied from student-times-gui\Enable-PushAcceptance, adapted for the Printer Installer.

  1. Turns on the WinRM listener + firewall rule (Enable-PSRemoting, works on a Public network too).
  2. Lets a local admin account log in remotely with a FULL token (LocalAccountTokenFilterPolicy=1);
     without this the push is silently downgraded and installing a driver fails with "access denied".
  3. Checks that the PC now answers on port 5985 and prints its name and IP addresses.
  Log: C:\ProgramData\RIT-PrinterInstaller\Logs\Enable-PushAcceptance.log
#>
$ErrorActionPreference = 'Stop'
$fail = 0
$logDir = Join-Path $env:ProgramData 'RIT-PrinterInstaller\Logs'
$logFile = Join-Path $logDir 'Enable-PushAcceptance.log'
function Say([string]$tag, [string]$msg) {
    Write-Host "[$tag] $msg"
    try {
        if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        Add-Content -LiteralPath $logFile -Value ('{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $tag, $msg)
    } catch { }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Say 'FAIL' 'Not running as administrator - nothing was changed. Use an elevated prompt (Splashtop Command Prompt normally is).'; exit 1 }

try { Enable-PSRemoting -Force -SkipNetworkProfileCheck | Out-Null; Say 'OK' 'WinRM listener + firewall rule enabled.' }
catch { Say 'FAIL' "Enable-PSRemoting: $($_.Exception.Message)"; $fail++ }

try {
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name LocalAccountTokenFilterPolicy -Value 1 -Type DWord -Force
    Say 'OK' 'Local admin accounts can authenticate remotely with a full token.'
} catch { Say 'FAIL' "LocalAccountTokenFilterPolicy: $($_.Exception.Message)"; $fail++ }

try { $svc = Get-Service WinRM; if ($svc.Status -eq 'Running') { Say 'OK' 'WinRM service is running.' } else { Say 'FAIL' "WinRM service is $($svc.Status)."; $fail++ } }
catch { Say 'FAIL' "WinRM service: $($_.Exception.Message)"; $fail++ }

try {
    $null = Test-WSMan -ComputerName localhost -ErrorAction Stop
    $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | ForEach-Object { $_.IPAddress })
    Say 'OK' "READY to receive printer pushes: $env:COMPUTERNAME  ($($ips -join ', '))"
} catch { Say 'FAIL' "This PC does not answer WinRM yet: $($_.Exception.Message -replace '\s+', ' ')"; $fail++ }

if ($fail -gt 0) { Say 'FAIL' "$fail step(s) failed."; exit 1 }
exit 0
