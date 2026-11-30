# Printer Installer catalog

What each manufacturer offers, as data. One file per vendor (`hp`, `brother`, `canon`, `epson`, `kyocera`),
shape in `..\CONTRACTS.md` ("Catalog"). The engine's `3-Options` matches `ModelPatterns` against the
printer's model (vendor prefix and "series" removed) and turns each hit into an option. Live lookups
(`..\providers\<vendor>.ps1`) add to this list; they never replace it.

## Check the catalog

```
py catalog\validate_catalog.py                 (Windows, from printer-installer\)
python3 catalog/validate_catalog.py            (WSL2 / Linux)
py catalog\validate_catalog.py --check-urls    (also asks each Url / SupportUrl whether it still answers)
```

It checks: required fields and allowed values (Kind, Track, Method, InstallerType), unique Ids across all
files, every `ModelPatterns` entry compiles (Python `re`; .NET-only syntax such as `(?<name>...)` is
rejected), `Url` and `SupportUrl` are https and on a host in `policy.json` `AllowedDomains` for that
vendor, `Signers` is non-empty and every name is also in `policy.json` `Signers` (it says which to add),
`SupportUrlTemplate` contains `{Model}`, and `Silent: true` has `SilentArgs` for Exe/Msi. Exit code 1 on
any failure. `--check-urls` only reports (WARN lines); it uses HEAD or a one-byte Range GET and never
downloads a file.

## Adding an entry

1. Find the package on the vendor's own support page. Copy the real file URL (or leave `Url` empty when
   the link sits behind a model selector or changes with every release; the engine then hands off to the
   technician with `SupportUrl`). Never guess a URL or a switch.
2. Add the package to `<vendor>.json`:
   - `Id`: `<vendor>-<what>` lower case, unique across all files.
   - `Kind`: `DriverOnly` (one model), `Universal` (one driver for many models), `ScanDriver`, `Suite`
     (the vendor's full software), `StoreApp`. `Track`: `Print`, `Scan` or `Both` (suites and store apps).
     `Method` must fit: DriverOnly -> VendorDriverOnly, Universal -> VendorUniversal, ScanDriver ->
     VendorScanDriver, Suite -> VendorSuite, StoreApp -> StoreApp.
   - `ModelPatterns`: regexes for the model WITHOUT the vendor prefix and without "series"
     (`MFC-L2750DW`, `LaserJet Pro MFP M428fdw`, `ECOSYS M2540dn`, `ET-4850`). Keep them tight; a loose
     pattern puts a wrong driver in the plan.
   - `InstallerType`: `Inf`, `Zip` (archive holding an INF), `Exe`, `Msi`, `StoreApp`, `None`, or `Auto`
     when the file type is not known until it is looked at.
   - `Silent` is `true` only with a switch taken from vendor documentation, and then `SilentArgs` is
     required for Exe and Msi. Otherwise `false` (the vendor window opens; the plan says so).
   - `RequiredByPrinter: true` only on a `StoreApp` entry for models where the vendor really requires the
     app. `RequiresCommandSet` (PCL, POSTSCRIPT, UFR) limits an entry to printers that speak it.
   - `Signers`: the Authenticode subject organisation, exactly as in `policy.json` `Signers`.
   - `Notes`: where the information came from (page, date) and anything unconfirmed.
   - `Verified`: `false`.
3. Add a new vendor download host to `policy.json` `AllowedDomains` only when the vendor really serves
   its files from it, and a new signer name to `Signers` only after reading it from a real signed file.
4. Run the validator until it prints `RESULT: PASS`.

## What `Verified` means

`Verified: false` (every entry today): the URL, switches and signer were taken from vendor pages and
documents, but nobody has run the package on a real PC with the tool. `Verified: true` means a full run
installed the printer from exactly this entry, the signature check passed against `Signers`, and the test
stage passed. Do not set it from reading a page.

## Merging a successful run back by hand

A finished run leaves `result.json` and `recipe\recipe.json` in its run folder (`%ProgramData%\
RIT-PrinterInstaller\Runs\...`). To fold what worked into the catalog:

1. In `recipe.json` read the steps and `PackageFiles`: the package file name, the INF or installer that
   was used, the exact `Args` of a `RunInstaller` step, and the `AddDriver` driver name.
2. In `result.json` read `PrintMethod` / `ScanMethod` and the option Id; find the same entry in the vendor
   file (or add one).
3. Copy the working values over: `Url` if the run downloaded it from a stable link, `InstallerType`,
   `SilentArgs` + `Silent: true` if the installer ran with no window, `InfHint` (INF file name),
   `DriverName` (the name `Add-PrinterDriver` accepted), `Architectures`. Add the model to
   `ModelPatterns` (keep it as a pattern, not a literal, when siblings behave the same).
4. The signer the run saw is in `run.log` (signature check line); make sure it is listed in `Signers` here
   and in `policy.json`.
5. Set `Verified: true`, put the date and the model in `Notes`, run the validator.

A pushed or kit install replays the same recipe, so a run that was only a push does not verify anything.

## Where the vendor's real URLs come from today (checked 2026-11-30)

- Brother: `download.brother.com/welcome/dlfNNNNNN/...` (the Universal PCL and BR-Script drivers have
  stable `dlf` ids in the catalog; model driver and scan driver links are read live).
- Kyocera: `www.kyoceradocumentsolutions.us/content/dam/download-center-americas-cf/us/drivers/drivers/...`
  (KX Driver zip and TWAIN driver have stable paths in the catalog).
- Canon: download pages redirect through `pdisp01.c-wss.com` to `gdlp01.c-wss.com`; file names carry the
  version, so only the live provider returns them.
- Epson: `ftp.epson.com/drivers/<model>_...exe` per model, read live from the model's support page.
- HP: driver pages are script-rendered; no direct URL could be obtained, so HP entries are hand-offs.
