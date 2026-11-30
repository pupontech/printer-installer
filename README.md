# Printer Installer

Installing a printer on a Windows PC usually means hunting for the right driver on the manufacturer's
site, guessing between "full software", "basic driver" and "universal driver", picking a port, and then
finding out the scanner doesn't work. Printer Installer does that work for you.

You tell it where the printer is (or let it look), and it:

1. **finds** the printer on the network, on USB, or as a shared printer on a server;
2. **asks the printer what it is** (make, model, what it can do, whether it can scan);
3. **lists every way the manufacturer offers to install it** on this PC;
4. **picks the best one** and tells you why, before changing anything;
5. **installs** the printer and the scanner;
6. **prints a test page** and checks Windows can see the scanner, and if something fails it removes
   what it just installed and tries the next-best way;
7. **writes a short report** you can paste into your job notes;
8. can **repeat the exact same install on the other PCs** in the office.

It works with HP, Brother, Canon, Epson and Kyocera printers out of the box. Other brands still work
through Windows' own driverless printing (IPP).

## Quick start

1. Download `printer-installer-<version>.zip` from the **Releases** page, right-click it and choose
   **Extract All...** (or copy the whole `printer-installer` folder to the PC).
2. Open the extracted folder, double-click **`START-HERE.bat`**, and say Yes to the administrator prompt.
3. Choose **Install**, type the printer's IP address (or leave it empty to search the network), and click
   through. The window shows the plan and asks once before it changes anything.

Not sure what it will do? Choose **Plan only**. It looks at the printer and the PC, shows what it
*would* install and why, and changes nothing.

Prefer a console? `Run-PrinterInstaller.bat` runs the same steps as a text menu.

### What you can type for the printer

| You type | Meaning |
|---|---|
| `192.168.1.50` or `printer-office` | A network printer at that address or name |
| `\\server\Office-Printer` | A printer shared from a print server |
| `usb` | A printer on a USB cable (it will ask you to plug it in at the right moment) |
| nothing | Search the network and USB, then pick from the list |

## The window's modes

| Mode | What it does |
|---|---|
| **Install** | The whole job: find, choose, install, test, report |
| **Plan only** | Shows what it would do. Changes nothing |
| **Install from a file** | You already downloaded the driver; point it at the file and it uses that |
| **Push to other PCs** | Repeats a successful install on other PCs in the office |
| **Undo a run** | Removes everything a run installed (you type UNDO to confirm) |

## How it chooses

Its preferences, in order:

1. **The manufacturer's basic driver for that exact model**: all the features (trays, double-sided,
   secure print), no extra software.
2. **The manufacturer's universal driver**: one driver for most of that brand's printers.
3. **Windows' built-in driverless printing (IPP)**: nothing to download, fewer features.
4. **A Windows built-in driver.**

Scanning is chosen separately: the manufacturer's scan driver first, then Windows' own driverless scanning.

Some situations override the order:

- **A print server already shares the printer**: it connects to that shared printer.
- **Windows protected print mode is on, or the PC is ARM-based** without a manufacturer driver for ARM:
  driverless printing only.
- **It never uses a "WSD" printer port.** Those ports cause jobs to stall and programs to freeze; it always
  uses a standard TCP/IP port instead.

All of these rules live in `policy.json`, so the order can be changed without touching the code.

## Where the drivers come from

1. **Its own list** of known packages per brand (`catalog\`).
2. **A live search** on the manufacturer's website (`providers\`).
3. **You**: if neither works (or a web filter blocks the download), it opens the manufacturer's page
   for that exact model, shows a folder, and waits for you to drop the downloaded file there.

It only runs a package that was downloaded over HTTPS from that manufacturer's own website **and** carries
a valid digital signature from that manufacturer.

## Safety

- Nothing changes until you approve the plan.
- It never removes a printer you already had unless you choose **Replace** and type REPLACE.
- Every run records exactly what it created, and **Undo removes only that**.
- If the test fails, it removes what it just installed before trying the next option. It does not
  improvise.
- No passwords are stored. The password for pushing to other PCs is kept in memory only, for that push.

## After a run

Each run has its own folder under `C:\ProgramData\RIT-PrinterInstaller\Runs\`. The window links to the
important files:

| File | What it is |
|---|---|
| `report.txt` | What was installed, how, why, the test results, and how to undo it |
| `jobcard.txt` | A few lines to paste into your job notes |
| `plan.json` | The full plan with every option considered and why it was or wasn't chosen |
| `run.log` | Everything that happened, step by step |
| `recipe\` | The exact install, ready to repeat on other PCs |

For network printers, the report reminds you to **reserve the printer's IP address in the router**, so it
doesn't move and break the printer later.

## Pushing to other PCs

After a successful install, choose **Push to other PCs**.

- Each target PC needs remote PowerShell turned on once: run `Enable-PushAcceptance.bat` on it as
  administrator.
- The window can search the network for PCs, shows which are ready, asks for an administrator login once,
  and installs one PC at a time.
- Each PC first checks the install fits it (same kind of processor, printer reachable). If it doesn't,
  that PC is skipped untouched and marked "needs its own run".
- USB printers, and manufacturer installers that open their own windows, can't be pushed remotely. Use
  **portable kit** instead (`engine\Export-Kit.ps1`): a folder with `Install-Printer.bat` that someone
  double-clicks on each PC.
- The default printer is set for whoever is signed in, or at their next sign-in.

## Requirements

- Windows 10 or 11, Windows PowerShell 5.1 (built in). Nothing else to install.
- Administrator rights on the PC (one prompt at the start).
- Internet access to the manufacturer's site, unless you supply the driver file yourself.

## Status

**Built and tested offline; not yet proven on real installs.** Every automated test passes (about 1,060
checks), and the "look but don't touch" steps have been run against a real printer. Before relying on it
for customers, it still needs:

- a real install of each method (basic driver, universal driver, driverless, shared printer, USB, the
  manufacturer's full software), with the test page, scanner check and Undo;
- the window run as administrator, on Windows 10, and on a laptop with screen scaling at 125% / 150%;
- a run where the administrator who approves the prompt is not the person signed in (the default printer
  must still land on the signed-in person);
- a push to a second PC, and a portable kit on a third.

The driver list is a starting point. Every entry is marked `"Verified": false` until it has worked on a
real PC. No manufacturer's silent-install switches are confirmed yet, so their installers open their own
windows for now. HP's live website search doesn't return drivers yet.

## For developers

| File | What |
|---|---|
| `ARCHITECTURE.md` | The design and the reasons behind it |
| `CONTRACTS.md` | The exact files, arguments, exit codes and question texts the parts agree on. Read it before changing any of them |
| `engine\` | One script per stage. The window and the console launcher both just run these |
| `gui\` | The window. `gui\steps.json` lists the steps; the window holds no install logic |
| `catalog\README.md` | How to add a driver package and mark it verified |

Tests (they change nothing on the PC):

```
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-HouseRules.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Find.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Decide.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Install.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Push.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\gui\Test-Gui.ps1      (about 8 minutes)
py catalog\validate_catalog.py          (python3 catalog/validate_catalog.py on Linux)
```

Code rules: Windows PowerShell 5.1, plain ASCII, no byte order mark, CRLF line endings in `.bat` files.
The version is in `VERSION`.
