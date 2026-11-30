# Printer Installer - contracts between the parts

Written 2026-11-30 from `ARCHITECTURE.md`. Every engine script, the catalog, the providers, the window
and push agree on what is written here. Change this file first, then the code.

## House rules (all files)

- Windows PowerShell 5.1. Pure ASCII, no BOM. `Set-StrictMode -Version 2.0`, `$ErrorActionPreference = 'Stop'`.
- `.bat` files: CRLF line ends, paren-safe path capture (`set "HERE=%~dp0"`).
- Every engine script starts with:
  ```powershell
  Import-Module (Join-Path $PSScriptRoot 'PrinterInstaller.Common.psm1') -Force -DisableNameChecking
  ```
  and uses its helpers (`Read-PiJson`, `Write-PiJson`, `Write-PiLog`, `Read-PiAnswer`, `Add-PiCreated`,
  `Exit-Pi`, ...). Do not edit `PrinterInstaller.Common.psm1` from a sub-task; put extra helpers in your
  own module next to it (`Install.Helpers.psm1`, `Find.Helpers.psm1`, ...) and report any change you need.
- JSON: written with `Write-PiJson` (UTF-8 without BOM, depth 20, temp file then move). Read with
  `Read-PiJson` (returns `$null` when missing or half-written). Arrays always wrapped with `@()` on read.
- No password, key or token in an argument, a prompt or the output. Child output goes to the run log.
- A script never removes anything that this run did not create, unless the technician asked for it by
  name and confirmed with a typed word.

## Layout

```
printer-installer\
  Run-PrinterInstallerGui.bat      window launcher
  Run-PrinterInstaller.bat         console launcher (fallback)
  VERSION                          e.g. 2026-11-30.1 - the only place the version lives
  policy.json                      ranking, hard rules, allowed domains, signers, configure defaults
  engine\
    PrinterInstaller.Common.psm1   shared helpers (owner: main thread)
    1-Find.ps1  2-Identify.ps1  3-Options.ps1  4-Decide.ps1
    Decide.psm1                    Get-PiInstallPlan: the pure function 4-Decide.ps1 calls
    Install-WithFallback.ps1       runs 5..8 per attempt as child processes, undoes + falls back
    5-Get.ps1  6-Install.ps1  7-Configure.ps1  8-Test.ps1  9-Report.ps1
    Undo.ps1                       removes what created.json lists (one attempt or the whole run)
    Recipe.psm1                    Invoke-PiRecipeSteps: the ONE executor for install steps
    Apply-Recipe.ps1               runs a saved recipe on this PC (push target, portable kit)
    Push-Recipe.ps1                live push over WinRM
    Export-Kit.ps1                 recipe -> portable kit folder
  catalog\<vendor>.json            hp, brother, canon, epson, kyocera
  catalog\validate_catalog.py      schema / domain / signer validator (py on Windows, python3 on WSL2)
  providers\<vendor>.ps1           live lookup, best effort
  gui\                             script-gui kit + steps.json (+ Gui.Tool.psm1 for the plan card)
  tests\                           Test-*.ps1, fixtures\, stubs\
```

Vendor keys (lower case, used in file names, `Vendor` fields and policy): `hp`, `brother`, `canon`,
`epson`, `kyocera`. Anything else is `other`.

## Run folder

`%ProgramData%\RIT-PrinterInstaller\Runs\<PC>-<yyyyMMdd-HHmmss>-<4 hex>` (the window's `RunRootBase`;
the console launcher makes the same shape). Every script takes `-RunRoot <folder>` and reads/writes only
inside it (plus the PC changes it is there to make). Files:

| File | Written by | Read by |
|---|---|---|
| `run.log` | everyone (append, `Write-PiLog`) | people |
| `found.json` | 1-Find | 2-Identify |
| `device.json`, `pc.json` | 2-Identify | 3, 4, 6, 7, 8, push check |
| `options.json` | 3-Options | 4-Decide |
| `plan.json` | 4-Decide | 5..9, window plan card |
| `state.json` | Install-WithFallback | 5..9 (current attempt, per-attempt outcome) |
| `package\attempt-<n>\<optionId>\` | 5-Get | 6-Install |
| `get-attempt-<n>.json` | 5-Get | 6-Install |
| `steps-attempt-<n>.json` | 6-Install (the steps it built and ran) | 9-Report (recipe) |
| `created.json` | 6, 7 (via `Add-PiCreated`) | Undo, 9-Report |
| `test-attempt-<n>.json` | 8-Test | Install-WithFallback, 9-Report |
| `result.json`, `report.txt`, `jobcard.txt` | 9-Report | window, people |
| `recipe\recipe.json`, `recipe\package\...` | 9-Report | Apply-Recipe, Push-Recipe, Export-Kit |

## Exit codes (every engine script)

| Code | Name | Meaning |
|---|---|---|
| 0 | Ok | done |
| 1 | Error | unexpected failure; stop |
| 2 | BadInput | missing/invalid argument or input file; stop |
| 3 | Declined | the technician said no; not a failure, stop quietly |
| 4 | NeedsInput | nothing found / an answer was needed and none was given (S to stop); stop |
| 5 | AllFailed | Install-WithFallback: every attempt failed and was undone |
| 6 | DoesNotFit | Apply-Recipe check: this target needs its own run; nothing changed |
| 7 | TestFailed | 8-Test: this attempt failed its test (Install-WithFallback reacts) |

Use `Exit-Pi -Code <name>` (writes a closing log line, then `exit <n>`).

## Arguments

```
1-Find.ps1      -RunRoot <dir> [-Target <ip|hostname|\\server\queue|usb>] [-PrintServer <name>] [-NoScan]
2-Identify.ps1  -RunRoot <dir> [-PrintServer <name>]
3-Options.ps1   -RunRoot <dir> [-NoLive]
4-Decide.ps1    -RunRoot <dir> [-Prefer <Method>] [-PrintOnly] [-Brief]   (-Brief: install runs, one line; the full plan is shown at approval)
Install-WithFallback.ps1 -RunRoot <dir> [-PackagePath <file or folder>] [-NoTestPage]   (-NoTestPage is passed on to 8-Test)
5-Get.ps1       -RunRoot <dir> -Attempt <n> [-PackagePath <file or folder>]
6-Install.ps1   -RunRoot <dir> -Attempt <n>
7-Configure.ps1 -RunRoot <dir> -Attempt <n>
8-Test.ps1      -RunRoot <dir> -Attempt <n> [-NoTestPage]
9-Report.ps1    -RunRoot <dir>
Undo.ps1        -RunRoot <dir> [-Attempt <n>]        (no -Attempt = whole run; asks first, see Prompts)
Apply-Recipe.ps1 -RecipeDir <dir> [-CheckOnly] [-LogDir <dir>]
Push-Recipe.ps1  -RecipeDir <dir> [-Targets <name,name>] [-Scan]
Export-Kit.ps1   -RecipeDir <dir> [-OutDir <dir>]
```

`-PackagePath` = "Install from a file" mode: 5-Get uses that file/folder instead of downloading (still
checks the signature).

## JSON shapes

All files carry `"SchemaVersion": 1`. Unknown extra fields are allowed; missing fields mean empty.

### found.json
```json
{ "SchemaVersion": 1, "Selected": 0,
  "Printers": [
    { "Id": "net-10.0.0.50", "Connection": "Network", "Address": "10.0.0.50", "HostName": "",
      "SharePath": "", "UsbInstanceId": "", "Manufacturer": "Brother", "Model": "MFC-L2750DW series",
      "Sources": ["Argument", "Mdns", "Snmp", "Usb", "ExistingQueue", "PrintServer"] } ] }
```
`Connection`: `Network` | `Usb` | `Shared`. `Selected` = index into `Printers` of the one to install.
For a USB printer not yet plugged in, `-Target usb` gives one entry with `Connection: Usb` and empty
`UsbInstanceId`.

How 1-Find builds and chooses the entries (2026-11-30; code in `engine\Find.Helpers.psm1`, tests in
`tests\Test-Find.ps1`):

- **Print server queues:** a SHARED queue is one `Shared` entry per share path (`\\srv\Color` and `\\srv\Mono`
  stay two choices even when both print to one IP), also when the server reaches the printer over a TCP/IP
  port. Only an UNSHARED server queue with a TCP/IP port gives a `Network` entry. A `Network` entry the scan
  found for the same device stays as a separate choice.
- **Choosing:** a `-Target` that gives exactly one entry is selected with no question (scripted runs). Every
  other case asks: a scan (also with one result: the printer wanted may be one the scan missed), `-Target usb`
  with several devices, and nothing found (NoPrinter).
- **Answers:** a whole number is a list choice and is checked against the list before anything else; out of
  range -> the reason, then the SAME list and question again (the window rebuilds its boxes from the last list
  printed), no new scan, no probe. Typed targets are checked by `Test-PiTargetText` before any address
  parsing: `usb`, `\\server\queue`, a dotted IPv4 with four parts, IPv6, or a host name; a bare number or a
  partial address ("3", "10.5") is refused (`[Net.IPAddress]` would read them as 0.0.0.3 / 10.0.0.5). An
  invalid `-Target` exits BadInput.

### device.json
```json
{ "SchemaVersion": 1, "Connection": "Network", "Address": "10.0.0.50", "HostName": "", "SharePath": "",
  "UsbInstanceId": "", "Manufacturer": "Brother", "Vendor": "brother", "Model": "MFC-L2750DW",
  "ModelRaw": "Brother MFC-L2750DW series", "DeviceId1284": "MFG:Brother;CMD:PJL,PCL,PCLXL,URF;MDL:...;",
  "CommandSets": ["PJL", "PCL", "PCLXL", "URF"],
  "Ipp":  { "Reachable": true, "Uri": "ipp://10.0.0.50/ipp/print", "MakeAndModel": "", "DocumentFormats": [], "IppEverywhere": true },
  "Snmp": { "Reachable": true, "SysDescr": "", "SysObjectId": "" },
  "Scan": { "IsMultifunction": true, "Escl": true, "WsdScan": false },
  "PortsOpen": { "9100": true, "631": true, "515": false, "80": true, "443": true },
  "SharedQueues": ["\\\\server\\queue"],
  "IdentifiedBy": ["Ipp", "Snmp"] }
```
`Model` is the model without vendor prefix and without "series"/"Printer" suffixes - this is what
catalog patterns match against. `SharedQueues` = queues on a print server that point at this printer
(from `-Target \\server\q`, `-PrintServer`, or this PC's existing connections).

### pc.json
```json
{ "SchemaVersion": 1, "ComputerName": "PC1", "OsCaption": "Microsoft Windows 11 Pro", "OsBuild": 26100,
  "Architecture": "x64", "ProtectedPrintMode": false, "IsElevated": true,
  "RunningAs": "PC1\\Admin", "SignedInUser": "PC1\\Student", "PsVersion": "5.1",
  "ExistingQueues": [ { "Name": "", "DriverName": "", "PortName": "", "PortType": "TcpIp", "HostAddress": "", "Shared": false, "IsConnection": false } ],
  "InstalledDrivers": [ { "Name": "", "Manufacturer": "", "Version": "", "Environment": "Windows x64" } ] }
```
`Architecture`: `x64` | `ARM64` | `x86`. `PortType`: `Wsd` | `TcpIp` | `Ipp` | `Usb` | `Shared` | `Other`.

### options.json
```json
{ "SchemaVersion": 1,
  "Options": [
    { "Id": "brother-driveronly-mfcl2750dw", "Track": "Print", "Method": "VendorDriverOnly",
      "Vendor": "brother", "Source": "Catalog", "Port": "TcpIp", "Available": true, "Notes": "",
      "Package": { "Url": "https://...", "SupportUrl": "https://...", "FileName": "", "Kind": "DriverOnly",
                   "Signers": ["Brother Industries, Ltd."], "Silent": true, "SilentArgs": "",
                   "InstallerType": "Inf", "InfHint": "", "DriverName": "Brother MFC-L2750DW series",
                   "Architectures": ["x64"] } } ] }
```
- `Track`: `Print` | `Scan` | `Both`.
- `Method` (print): `SharedQueue`, `VendorDriverOnly`, `VendorUniversal`, `Ipp`, `WindowsUpdate`, `BuiltIn`;
  (scan): `VendorScanDriver`, `DriverlessScan`; (both): `VendorSuite`, `StoreApp`.
- `Source`: `Catalog` | `Live` | `Builtin` (Windows's own: IPP class driver, WU, inbox, driverless scan) | `Handoff`.
- `Port`: `TcpIp` | `Ipp` | `Usb` | `Shared` | `None` (scan-only options).
- `InstallerType`: `Inf` (extract, pnputil/Add-PrinterDriver), `Exe` (vendor installer, `SilentArgs`),
  `Msi`, `Zip` (archive holding an INF), `StoreApp`, `None` (built-in, nothing to fetch).
- `Available: false` + `Notes` = listed but not usable here (kept so the plan can say why).
- A `Handoff` option has an empty `Url` and a `SupportUrl` the technician opens.

### policy.json
```json
{ "SchemaVersion": 1,
  "PrintRanking": ["SharedQueue", "VendorDriverOnly", "VendorUniversal", "Ipp", "WindowsUpdate", "BuiltIn"],
  "ScanRanking":  ["VendorScanDriver", "DriverlessScan"],
  "Rules": { "SharedQueueWins": true, "ProtectedPrintModeIppOnly": true, "Arm64IppUnlessVendorArm64": true,
             "UsbPlugAndPlay": true, "NeverWsdPort": true, "SuiteOnlyWhenNeeded": true, "StoreAppOnlyWhenRequired": true },
  "MaxAttempts": 4,
  "AllowedDomains": { "hp": ["hp.com"], "brother": ["brother.com"], "...": [] },
  "Signers": { "hp": ["HP Inc."], "brother": ["Brother Industries, Ltd."], "microsoft": ["Microsoft Windows", "Microsoft Corporation"] },
  "Configure": { "PaperSize": "A4", "Duplex": "", "SnmpStatusOff": true, "QueueNameFormat": "{Vendor} {Model} ({Address})" } }
```
A domain matches when the URL host equals it or ends with `.` + it, and the URL is `https`.
`Duplex: ""` = leave the driver's default.

### plan.json
```json
{ "SchemaVersion": 1, "CreatedAt": "2026-11-30T12:00:00",
  "Printer": { "Connection": "Network", "Address": "10.0.0.50", "SharePath": "", "Vendor": "brother", "Model": "MFC-L2750DW" },
  "QueueName": "Brother MFC-L2750DW (10.0.0.50)",
  "Print": { "Chosen": "brother-driveronly-mfcl2750dw", "Fallbacks": ["brother-universal", "ipp"] },
  "Scan":  { "Chosen": "brother-scan-mfcl2750dw", "Fallbacks": ["driverless-scan"], "NotNeededReason": "" },
  "Attempts": [ { "Index": 0, "Print": "brother-driveronly-mfcl2750dw", "Scan": "brother-scan-mfcl2750dw" },
                { "Index": 1, "Print": "brother-universal", "Scan": "driverless-scan" } ],
  "Reasons": [ { "OptionId": "...", "Track": "Print", "Verdict": "Chosen", "Rule": "", "Reason": "plain English" } ],
  "UserInputNeeded": [ { "Kind": "ExistingQueue", "Text": "plain English", "OptionId": "" } ],
  "Options": [ { "...": "full copies of every option referenced by Attempts" } ] }
```
- `Verdict`: `Chosen` | `Fallback` | `Excluded` | `NotAvailable`. `Rule` names the policy rule key for
  exclusions (`NeverWsdPort`, `ProtectedPrintModeIppOnly`, ...).
- `Attempts` is the full try-order (max `policy.MaxAttempts`); a suite option appears as both Print and Scan.
  `Scan` is `""` when the printer has no scanner or `-PrintOnly`.
- `UserInputNeeded.Kind`: `PickPrinter`, `PlugInUsb`, `ManualDownload`, `ExistingQueue`, `InteractiveInstaller`.
- 4-Decide changes nothing and asks nothing. Later stages need only `plan.json` + `device.json` + `pc.json`.

### state.json
```json
{ "SchemaVersion": 1, "CurrentAttempt": 0, "Succeeded": -1,
  "Attempts": [ { "Index": 0, "Outcome": "Pending|Ok|Failed|Undone", "FailedStage": "", "Message": "" } ] }
```

### created.json
```json
{ "SchemaVersion": 1,
  "Items": [ { "Attempt": 0, "Kind": "DriverStore", "Name": "oem42.inf", "Detail": {}, "CreatedAt": "...",
               "Undo": "pnputil /delete-driver oem42.inf" } ] }
```
`Kind`: `DriverStore` (pnputil-staged INF, `Name` = oemNN.inf), `PrinterDriver`, `Port`, `Queue`,
`Connection` (shared-queue connection, per-machine), `Software` (`Detail.UninstallString`), `ScanDevice`,
`UserTask` (scheduled task created to apply the user part), `Setting` (`Detail.Before` for restore).
Record an item ONLY after creating it and ONLY if it did not exist before the run. `Add-PiCreated`
appends; `Undo.ps1` removes in reverse order.

### steps-attempt-<n>.json and recipe\recipe.json
The install is always expressed as a list of steps, run by `Invoke-PiRecipeSteps` (Recipe.psm1). 6-Install
builds the steps from the plan and runs them; the recipe is the same steps, copied with their package
files, so push replays exactly what worked.
```json
{ "SchemaVersion": 1, "ToolVersion": "2026-11-30.1", "CreatedOn": "PC1", "CreatedAt": "...",
  "Printer": { "Connection": "Network", "Address": "10.0.0.50", "Vendor": "brother", "Model": "MFC-L2750DW" },
  "Requirements": { "Architecture": ["x64"], "ProtectedPrintMode": false, "NeedsReachable": "10.0.0.50", "Interactive": false },
  "Steps": [
    { "Kind": "StageInf",      "Inf": "package\\brother\\x64\\BRPRI20A.INF" },
    { "Kind": "AddDriver",     "Name": "Brother MFC-L2750DW series" },
    { "Kind": "AddTcpIpPort",  "Name": "IP_10.0.0.50", "Address": "10.0.0.50", "Protocol": "Raw", "PortNumber": 9100, "SnmpEnabled": false },
    { "Kind": "AddIppPrinter", "Name": "...", "Uri": "ipp://10.0.0.50/ipp/print" },
    { "Kind": "AddPrinter",    "Name": "...", "DriverName": "...", "PortName": "IP_10.0.0.50" },
    { "Kind": "AddConnection", "Path": "\\\\server\\queue" },
    { "Kind": "RunInstaller",  "File": "package\\brother\\setup.exe", "Args": "/s", "Interactive": false },
    { "Kind": "WaitUsbDevice", "Vendor": "brother", "Model": "MFC-L2750DW", "TimeoutSec": 600 },
    { "Kind": "Configure",     "Queue": "...", "PaperSize": "A4", "Duplex": "" },
    { "Kind": "UserDefault",   "Queue": "...", "SetDefault": true } ],
  "PackageFiles": [ { "Path": "package\\brother\\x64\\BRPRI20A.INF", "Sha256": "..." } ] }
```
Paths in steps are relative to the folder holding the steps file (run folder or recipe folder).

### result.json
```json
{ "SchemaVersion": 1, "Ok": true, "Queue": "...", "PrintMethod": "VendorDriverOnly", "ScanMethod": "VendorScanDriver",
  "Attempt": 0, "TestPage": "Printed|Failed|Skipped", "ScannerListed": true, "Recipe": "recipe\\recipe.json",
  "Pushable": true, "PushNotes": "", "Reminders": ["Reserve 10.0.0.50 in the router (DHCP reservation)."],
  "UndoCommand": "Undo.ps1 -RunRoot ..." }
```

## Console text (rule, 2026-11-30)

Everything a technician sees in the console or the window is plain, short English for someone who has never
read this file. The run log (`Write-PiLog` without `-Show`) keeps the technical detail.

- **Never on screen:** option ids (`brother-handoff-print-ql-700`), Method/Source/Connection/Kind values
  (`VendorDriverOnly`, `Handoff`, `Usb`, `ManualDownload`), JSON field or file names, exit-code names, stage
  numbers, zero-based counters ("attempt 0"), raw lists of sources ("[Snmp]"), `$null`/True/False, stack
  traces. Use the Common helpers: `Get-PiPrinterText` ("Brother QL-700 on USB"), `Get-PiMethodText` /
  `Get-PiOptionText` ("the manufacturer's driver for this model"), `Get-PiVendorName` ("HP").
- **Shape:** say what is happening now ("Downloading the driver from Brother..."), what happened ("Driver
  installed."), and on a problem what it means and what to do next ("The test page did not print. Trying the
  next way: Windows' built-in driverless printing."). Count tries from 1: "Try 1 of 2".
- Lines under about 100 characters; wrap a long sentence onto a second indented line rather than cut it.
  Show each fact once.
- Headings are a short phrase on their own line ("The plan", "Done"); no ALL CAPS, no `===` banners.
- **Links the window turns into buttons** (prompt `Links` in `gui\steps.json`), exact prefixes, own line:
  - `  Download page: <https URL>` -> button "Open the download page" (opened in the normal, non-admin browser)
  - `  Save the file in: <folder>` -> button "Open the folder"
  5-Get prints both before the ManualDownload question; the plan summary prints `Download page:` for any
  hand-off option, so the ApprovePlan dialog offers the button too.
- The question texts in the Prompts table below do NOT change with this rule (the window matches them).

## Prompts (exact text - the window matches these byte for byte)

Every question: `Write-Host '<text>' -NoNewline` then a bare `Read-Host` (use `Read-PiAnswer -Question`).
Answers are compared case-insensitively after trimming. Empty answer = the default shown in capitals.

| Id | Script | Exact text | Answers |
|---|---|---|---|
| PickPrinter | 1-Find | `Type the number of the printer to install, or its IP address (S to stop): ` | number / IP / name / S |
| NoPrinter | 1-Find | `No printer was found. Type the printer's IP address or name (S to stop): ` | IP / name / S |
| ApprovePlan | Install-WithFallback | `Install the printer as planned? [y/N] ` | y / n |
| ExistingQueue | 6-Install | `A printer for this device is already installed. Keep it and add the new one, or replace it? [K/r/s] ` | K (default) / R / S |
| ConfirmReplace | 6-Install | `Type REPLACE to remove the existing printer and install the new one: ` | exactly REPLACE, anything else = keep both |
| PlugInUsb | 6-Install (WaitUsbDevice) | `Plug in the printer's USB cable and turn the printer on, then press Enter (S to stop): ` | Enter / S |
| ManualDownload | 5-Get | `Put the downloaded file in the folder shown above, then press Enter (S to stop): ` | Enter / S |
| ConfirmUndo | Undo (whole run only) | `Type UNDO to remove everything this run installed: ` | exactly UNDO |
| ApplyRecipe | Apply-Recipe (not -CheckOnly) | `Install the printer from this recipe? [y/N] ` | y / n |
| ApprovePush | Push-Recipe | `Push the printer to the PCs marked READY? [y/N] ` | y / n |

Before asking, a script prints the information the answer depends on (the list, the plan summary, the
folder and URL) on normal lines, so the window can show the last lines in the dialog.

Install-WithFallback prints the plan summary (chosen, reason, fallbacks, input needed) before
ApprovePlan. When there is no open question beyond approval, ApprovePlan is still asked: installing
changes the PC, and there is no auto-approve switch.

## Providers (`providers\<vendor>.ps1`)

Dot-sourced by 3-Options. Each defines exactly one function:
```powershell
function Get-PiVendorLiveOptions {   # name is the same in every provider file; 3-Options dot-sources one file at a time
    param([Parameter(Mandatory)]$Device, [Parameter(Mandatory)]$Pc, [Parameter(Mandatory)]$Policy)
    # returns @() of option objects (shape above, Source = 'Live'); never throws (catch -> @())
    # 15 s total time budget; HTTPS only; only AllowedDomains for the vendor
}
```

## Catalog (`catalog\<vendor>.json`)
```json
{ "SchemaVersion": 1, "Vendor": "brother", "Manufacturer": "Brother", "UpdatedAt": "2026-11-30",
  "SupportUrlTemplate": "https://support.brother.com/g/b/productsearch.aspx?c=us&lang=en&q={Model}",
  "Packages": [
    { "Id": "brother-universal-pcl", "Kind": "Universal", "Track": "Print", "Method": "VendorUniversal",
      "ModelPatterns": ["^(HL|MFC|DCP)-"], "Url": "https://...", "SupportUrl": "https://...",
      "FileName": "", "InstallerType": "Exe", "Silent": true, "SilentArgs": "...", "InfHint": "",
      "DriverName": "Brother Laser Type1 Class Driver", "Architectures": ["x64"], "Signers": ["Brother Industries, Ltd."],
      "RequiresCommandSet": "PCL", "Notes": "", "Verified": false } ] }
```
`ModelPatterns` are .NET regexes matched case-insensitively against `device.Model`. `Verified: false` =
URL/switches taken from vendor documentation but not yet run on a real PC. `{Model}` in URLs is
URL-encoded `device.Model`.
