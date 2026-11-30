# Printer Installer - architecture

Status: built 2026-11-30 (all six phases of the build order), tested offline only - see README.md "Status". Design written 2026-11-30.

A technician tool that installs a printer (print and scan) on a Windows PC with as little input as
possible. It looks at every way the manufacturer offers to install the printer, picks the best one,
installs it, tests it, and can then push the same install to other PCs in the office.

## Decisions (owner, 2026-11-30)

| Question | Decision |
|---|---|
| Who runs it | A technician, at the PC or over Splashtop |
| Connection types | Network, USB and shared queues (`\\server\printer`) |
| Scope | Print and scan |
| Default preference | Manufacturer's driver first, driverless second |
| Brands | The top five: HP, Brother, Canon, Epson, Kyocera (Kyocera is the office-copier pick; swap for Xerox or Ricoh if that fits the customers better) |
| Packages | Downloaded on the PC at run time |
| Several PCs | Install on one PC, then an option to push the same install to others |
| Window | Built on https://github.com/pupontech/Script-Gui-Architecture (the `script-gui` skill in this repo) |

## Shape

A loose tool at `printer-installer/` (like `remote-diagnostics/`), in two layers:

- **Engine:** staged PowerShell 5.1 scripts in `engine\`. Each stage reads and writes JSON files in
  one run folder and reports through exit codes. All the tool's logic lives here.
- **Window:** the script-gui kit (`gui\steps.json`, `gui\Start-Gui.ps1`, `gui\Gui.Core.psm1`,
  `gui\MainWindow.xaml`). It only starts the engine's scripts as child processes and shows the files
  they write. It holds no tool logic.

A plain `.bat` console launcher runs the same stages and stays as the fallback.

```
printer-installer\
  Run-PrinterInstallerGui.bat     window launcher (one admin prompt)
  Run-PrinterInstaller.bat        console launcher (fallback)
  VERSION                         the one place the version lives
  policy.json                     hard rules and ranking, as data
  engine\                         stage scripts, fixed names
  catalog\<vendor>.json           what each manufacturer offers
  providers\<vendor>.ps1          live lookup on the vendor's site
  gui\                            script-gui kit + steps.json
  tests\                          fixtures, stub runs, kit tests
```

## Stages

| # | Stage | What it does | Writes |
|---|---|---|---|
| 1 | Find | Takes an IP or name, or scans: mDNS, SNMP sweep, USB devices, existing queues | `found.json` |
| 2 | Identify | Asks the printer what it is (SNMP, IPP attributes, USB device ID) and reads the PC: Windows build, x64 or ARM64, protected print mode, existing queues and drivers | `device.json`, `pc.json` |
| 3 | Options | Lists every install method available for this printer on this PC, for print and for scan | `options.json` |
| 4 | Decide | Applies the hard rules, ranks, picks the best pair, keeps the runners-up as fallbacks, lists any user input needed | `plan.json` |
| 5 | Get | Downloads or locates the package, verifies it, extracts it | `package\` |
| 6 | Install | Driver, port, queue, scan driver (or the vendor's silent installer) | `created.json` |
| 7 | Configure | Machine part: queue name, paper size, duplex, SNMP status off. User part: default printer, print preferences | |
| 8 | Test | Checks the port, prints a test page, checks Windows lists the scanner. On failure, undoes only what this run created and tries the next fallback | |
| 9 | Report | Summary, undo information, text to paste in the job card, and the recipe for pushing | `result.json`, `recipe\` |

Stages 1 to 4 change nothing on the PC, so "Plan only" is a safe mode.

Decide is a pure function: `device.json` + `pc.json` + `options.json` + `policy.json` in,
`plan.json` out, with a written reason for each option. That makes it testable with fixture files
and no printer.

## Install methods and ranking

Print and scan are two separate tracks. Decide picks the best pair.

**Print track**

| Rank | Method | Notes |
|---|---|---|
| 1 | Manufacturer driver-only package for the model, on a Standard TCP/IP port | Full features (trays, finishing, PIN print), no extra software, installs silently |
| 2 | Manufacturer universal driver (HP UPD, Brother, Canon Generic Plus, Kyocera KX, ...) | One package covers most of a brand |
| 3 | Driverless IPP (Microsoft's built-in class driver) | Nothing to download; fewer features |
| 4 | Windows Update or built-in driver | Often old or basic |

**Scan track**

| Rank | Method | Notes |
|---|---|---|
| 1 | Manufacturer scan driver (TWAIN/WIA) plus its scan utility | |
| 2 | Driverless network scan through Windows' own scan support | No software to install |

**Covers both tracks**

- **Manufacturer full software suite:** chosen when the manufacturer only ships scanning inside the
  suite, or when nothing lighter exists.
- **Store app (HP Smart and similar):** only when the printer requires it.

**Hard rules, applied before ranking**

- Windows protected print mode is on: IPP only.
- ARM64 PC: IPP, unless the manufacturer has an ARM64 driver.
- USB printer: the plug-and-play path (stage the package, then the device).
- The site has a print server sharing this printer: the shared queue wins outright.
- Never a WSD print port (a real case: jobs stalled and the program froze).

The ranking and the hard rules live in `policy.json`, so the order can change without touching code.

Out of scope: scan-to-folder and scan-to-email, which are set up on the printer itself.

## Where the manufacturer's options come from

Three layers, tried in this order:

1. **Curated catalog** (`catalog\<vendor>.json`): model patterns mapped to packages, each with the
   vendor URL, package kind (driver-only, universal, scan driver, suite), expected signer, silent
   switches, driver name and architecture.
2. **Live vendor lookup** (`providers\<vendor>.ps1`), one small script per brand. Best effort,
   because vendor sites change.
3. **Hand-off to the technician:** the tool opens the vendor's support page for the exact model and
   asks for the file to be dropped into a folder. The engine inspects the file and carries on. This
   is also the path when a filter such as Netfree blocks the download (send the file over Splashtop).

Trust: a package runs only if it came over HTTPS from an allowed vendor domain and carries a valid
signature from the expected vendor. No fixed file hash, because vendors replace files in place.

Brands outside the five still work through driverless IPP, Windows Update or the hand-off.

Each successful run saves what worked, so it can be merged back into the catalog.

## Connection types

- **Network:** Standard TCP/IP port to the printer's address. The report reminds the technician to
  reserve the address in the router.
- **USB:** the package is staged first, then the tool waits for the device. "Plug in the printer
  now" is an announced user-input item.
- **Shared queue:** the driver is installed as admin first, then the connection is added for all
  users of the PC. A normal connection only lands on the account that ran it, which is the wrong
  account when the technician elevates with a different admin login.

Default printer and print preferences belong to the signed-in user, so the user part of Configure
runs as that user, not as the elevating admin.

## User input

Most runs need none beyond the one admin prompt at the start.

Decide writes a `UserInputNeeded` list into `plan.json`. The window shows it on a **plan card**
before anything changes on the PC, together with the chosen method, the reason, and the fallbacks.
Possible items:

- No printer found, or several found: pick one or type the IP.
- USB printer not connected yet: plug it in.
- The package must be downloaded by hand.
- A queue for this printer already exists: keep both (default) or replace it. Replace is a
  typed-word confirmation.
- The vendor installer has no silent mode, so its own window will open.

This fits the kit's "no auto-approve switch" rule: when the plan has no open question, the engine
asks nothing. Inputs such as the IP and the model arrive as arguments from the window's Asks. The
questions the engine does ask are printed with `Write-Host '<text>' -NoNewline` and read with a bare
`Read-Host`, and the window answers them over stdin after a dialog.

## The window

| Mode | What runs |
|---|---|
| Install | All stages |
| Plan only | Stages 1 to 4, changes nothing |
| Install from a file | Skips the download; the technician supplies the package |
| Push to other PCs | Replays a saved recipe on other PCs (offered on the finish panel after a successful install) |

- Install is a locked step: the window cannot be closed while it runs.
- Results on the finish panel: the plan, the report, the log, and the undo information.
- The only tool-specific panel is the plan card, filled by a hook after Decide.

## Push after installing on one

A successful run saves a **recipe**: the verified package, the exact steps that worked, and the
settings. Push replays the recipe and does not decide again.

- **Live push** over WinRM, reusing the `student-times-gui` pattern: network scan, READY list,
  credential kept in memory only, `Enable-PushAcceptance` once per PC. The package is copied through
  the session, so every PC gets the same verified files.
- **Portable kit:** the recipe exported as a folder with its own launcher, for PCs WinRM cannot
  reach and for installs that are not silent.
- **Check on each target:** the target confirms the recipe fits (x64 or ARM64, protected print mode,
  printer reachable). If it does not, it reports "needs its own run" and changes nothing.
- **Limits:** USB printers and installers that open their own window cannot be pushed live; they go
  by kit. The user part (default printer) is applied at the next sign-in on each target.

## Safety rules

- Nothing existing is removed unless the technician asks for it by name and confirms.
- Everything the run creates is recorded in `created.json`, and undo removes only that.
- Only signed vendor packages run.
- No passwords or secrets in arguments, prompts or output: child output is saved to the run log.
- A failed test falls back to the next option in the plan; it does not improvise.

## Fit with this repo's rules

- **Script names:** `steps.json` needs fixed script paths, so the engine scripts keep fixed names in
  `engine\` and the version lives in the one `VERSION` file. This is the existing exception to the
  dated-filename rule for scripts nobody picks by filename.
- **Platform:** Windows-only by nature (printers, WPF). The catalog validator is Python, so it runs
  on Windows (`py`) and WSL2 (`python3`).
- **House rules of the kit:** PowerShell 5.1, pure ASCII, no BOM, CRLF in `.bat` files.
- **Reuse:** the port logic from `remote-diagnostics\Switch-PrinterToTcpIp`, and the print-queue
  audit block from the pull tools for the "existing queues" read.
- **When built:** add the component to the encyclopedia (`components.json`, page, `check`) and decide
  on a NAS copy under the tools share.

## Tests

- Decide: fixture files per case (protected print mode, ARM64, USB, print server, each brand,
  nothing found), compared with expected `plan.json`.
- Catalog: a validator for schema, allowed domains and signer names.
- Window: the kit's own tests, plus runs of the real `steps.json` against stub copies of the engine
  scripts. Tests never drive the real scripts.
- On a real PC (a person must do these): the admin prompt, a real install of each method, a push to
  a second PC, Windows 10, a scaled screen, and a run as a different admin than the signed-in user.

## Build order

1. Engine stages 1 to 4 for network printers, with the Decide fixtures and one brand (Brother).
2. Get, Install, Configure, Test and Report for the print track, then the window.
3. Scan track.
4. USB and shared queues.
5. The other four brand providers.
6. Recipe, live push and portable kit.

Each phase is usable on its own. Push comes last because it depends on a recipe format that the
earlier phases will shape.
