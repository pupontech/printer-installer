#!/usr/bin/env python3
"""Validate printer-installer catalog\\<vendor>.json files against CONTRACTS.md and policy.json.

Usage:  py catalog\\validate_catalog.py [--check-urls] [--policy FILE] [catalog files...]      (Windows)
        python3 catalog/validate_catalog.py [--check-urls]                                    (WSL2)

Stdlib only. Prints PASS/FAIL lines, exit 1 on any failure.
--check-urls (off by default): HEAD (fallback: GET with Range 0-0) on each non-empty Url and on each
SupportUrlTemplate (with a sample model); reports the HTTP status. Never downloads a full file.
"""
import argparse
import json
import re
import sys
from pathlib import Path
from urllib.parse import urlparse, quote

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent

VENDORS = ("hp", "brother", "canon", "epson", "kyocera")
KINDS = {"DriverOnly", "Universal", "ScanDriver", "Suite", "StoreApp"}
TRACKS = {"Print", "Scan", "Both"}
PRINT_METHODS = {"SharedQueue", "VendorDriverOnly", "VendorUniversal", "Ipp", "WindowsUpdate", "BuiltIn"}
SCAN_METHODS = {"VendorScanDriver", "DriverlessScan"}
BOTH_METHODS = {"VendorSuite", "StoreApp"}
METHODS = PRINT_METHODS | SCAN_METHODS | BOTH_METHODS
# Catalog entries are packages, so the built-in / queue methods are not expected here, but they are legal.
INSTALLER_TYPES = {"Inf", "Exe", "Msi", "Zip", "StoreApp", "None", "Auto"}
ARCHS = {"x64", "ARM64", "x86"}
KIND_METHOD = {
    "DriverOnly": {"VendorDriverOnly"},
    "Universal": {"VendorUniversal"},
    "ScanDriver": {"VendorScanDriver"},
    "Suite": {"VendorSuite"},
    "StoreApp": {"StoreApp"},
}
REQUIRED_TOP = ("SchemaVersion", "Vendor", "Manufacturer", "UpdatedAt", "SupportUrlTemplate", "Packages")
REQUIRED_PKG = ("Id", "Kind", "Track", "Method", "ModelPatterns", "Url", "SupportUrl", "FileName",
                "InstallerType", "Silent", "SilentArgs", "InfHint", "DriverName", "Architectures",
                "Signers", "Notes", "Verified")
STRING_PKG = ("Id", "Kind", "Track", "Method", "Url", "SupportUrl", "FileName", "InstallerType",
              "SilentArgs", "InfHint", "DriverName", "Notes")

failures = 0


def fail(where, msg):
    global failures
    failures += 1
    print("FAIL  %s: %s" % (where, msg))


def ok(where, msg):
    print("PASS  %s: %s" % (where, msg))


def host_allowed(url, domains):
    try:
        u = urlparse(url)
    except ValueError:
        return False, "not a valid URL"
    if u.scheme != "https":
        return False, "not https"
    h = (u.hostname or "").lower()
    if not h:
        return False, "no host"
    for d in domains:
        d = d.lower()
        if h == d or h.endswith("." + d):
            return True, ""
    return False, "host %s is not in policy AllowedDomains (allowed: %s)" % (h, ", ".join(domains) or "none")


def regex_problem(pat):
    # .NET-only syntax that Python re rejects or reads differently.
    if re.search(r"\(\?<(?![=!])", pat):
        return "named group (?<name>...) is .NET syntax; use (?P<name>...) or a plain group"
    if re.search(r"\\[pP]\{", pat):
        return "\\p{...} classes are not portable to Python re"
    if "(?i)" in pat and not pat.startswith("(?i)"):
        return "inline (?i) must be at the start (matching is already case-insensitive)"
    try:
        re.compile(pat, re.IGNORECASE)
    except re.error as e:
        return "does not compile: %s" % e
    return ""


def check_file(path, policy, seen_ids):
    name = path.name
    try:
        doc = json.loads(path.read_bytes().decode("utf-8"))
    except Exception as e:  # noqa
        fail(name, "not valid JSON/UTF-8: %s" % e)
        return None
    raw = path.read_bytes()
    before = failures
    if raw.startswith(b"\xef\xbb\xbf"):
        fail(name, "has a BOM")
    try:
        raw.decode("ascii")
    except UnicodeDecodeError:
        fail(name, "contains non-ASCII characters")
    if not isinstance(doc, dict):
        fail(name, "top level is not an object")
        return None
    for k in REQUIRED_TOP:
        if k not in doc:
            fail(name, "missing top-level field %s" % k)
    if doc.get("SchemaVersion") != 1:
        fail(name, "SchemaVersion must be 1")
    vendor = doc.get("Vendor")
    if vendor not in VENDORS:
        fail(name, "Vendor %r not one of %s" % (vendor, ", ".join(VENDORS)))
    elif path.stem != vendor:
        fail(name, "file name should be %s.json for Vendor %s" % (vendor, vendor))
    domains = list((policy.get("AllowedDomains") or {}).get(vendor, []))
    signers_pol = list((policy.get("Signers") or {}).get(vendor, []))
    ms_signers = list((policy.get("Signers") or {}).get("microsoft", []))
    if not domains:
        fail(name, "policy.json AllowedDomains has no entry for %s" % vendor)
    tmpl = doc.get("SupportUrlTemplate", "")
    if not isinstance(tmpl, str) or "{Model}" not in tmpl:
        fail(name, "SupportUrlTemplate must contain {Model}")
    else:
        good, why = host_allowed(tmpl.replace("{Model}", "X"), domains)
        if not good:
            fail(name, "SupportUrlTemplate: %s" % why)
    pkgs = doc.get("Packages")
    if not isinstance(pkgs, list) or not pkgs:
        fail(name, "Packages must be a non-empty list")
        return doc
    for i, p in enumerate(pkgs):
        pid = p.get("Id") if isinstance(p, dict) else None
        where = "%s[%s]" % (name, pid or i)
        if not isinstance(p, dict):
            fail(where, "package is not an object")
            continue
        for k in REQUIRED_PKG:
            if k not in p:
                fail(where, "missing field %s" % k)
        for k in STRING_PKG:
            if k in p and not isinstance(p[k], str):
                fail(where, "%s must be a string" % k)
        for k in ("Silent", "Verified"):
            if k in p and not isinstance(p[k], bool):
                fail(where, "%s must be true/false" % k)
        if "RequiredByPrinter" in p:
            if not isinstance(p["RequiredByPrinter"], bool):
                fail(where, "RequiredByPrinter must be true/false")
            elif p["RequiredByPrinter"] and p.get("Kind") != "StoreApp":
                fail(where, "RequiredByPrinter true is only for StoreApp entries")
        if "RequiresCommandSet" in p and not isinstance(p["RequiresCommandSet"], str):
            fail(where, "RequiresCommandSet must be a string")
        # ids
        if isinstance(pid, str) and pid:
            if pid in seen_ids:
                fail(where, "Id also used in %s" % seen_ids[pid])
            else:
                seen_ids[pid] = name
            if not re.match(r"^[a-z0-9][a-z0-9-]*$", pid):
                fail(where, "Id should be lower case letters, digits and hyphens")
            if vendor in VENDORS and not pid.startswith(vendor + "-"):
                fail(where, "Id should start with %s-" % vendor)
        else:
            fail(where, "Id missing or empty")
        # enums
        kind, track, method = p.get("Kind"), p.get("Track"), p.get("Method")
        if kind not in KINDS:
            fail(where, "Kind %r not in %s" % (kind, sorted(KINDS)))
        if track not in TRACKS:
            fail(where, "Track %r not in %s" % (track, sorted(TRACKS)))
        if method not in METHODS:
            fail(where, "Method %r not in %s" % (method, sorted(METHODS)))
        else:
            if track == "Print" and method not in PRINT_METHODS:
                fail(where, "Track Print needs a print Method")
            if track == "Scan" and method not in SCAN_METHODS:
                fail(where, "Track Scan needs a scan Method")
            if track == "Both" and method not in BOTH_METHODS:
                fail(where, "Track Both needs Method VendorSuite or StoreApp")
            if kind in KIND_METHOD and method not in KIND_METHOD[kind]:
                fail(where, "Kind %s does not go with Method %s" % (kind, method))
        itype = p.get("InstallerType")
        if itype not in INSTALLER_TYPES:
            fail(where, "InstallerType %r not in %s" % (itype, sorted(INSTALLER_TYPES)))
        if kind == "StoreApp" and itype not in ("StoreApp", "Auto"):
            fail(where, "StoreApp entries use InstallerType StoreApp")
        # patterns
        pats = p.get("ModelPatterns")
        if not isinstance(pats, list) or not pats or not all(isinstance(x, str) and x for x in pats):
            fail(where, "ModelPatterns must be a non-empty list of non-empty strings")
        else:
            for pat in pats:
                why = regex_problem(pat)
                if why:
                    fail(where, "ModelPattern %r: %s" % (pat, why))
        # urls
        url = p.get("Url", "")
        surl = p.get("SupportUrl", "")
        if isinstance(url, str) and url:
            good, why = host_allowed(url, domains)
            if not good:
                fail(where, "Url: %s" % why)
        if isinstance(surl, str) and surl:
            good, why = host_allowed(surl.replace("{Model}", "X"), domains)
            if not good:
                fail(where, "SupportUrl: %s" % why)
        elif not url:
            fail(where, "needs a SupportUrl when Url is empty (hand-off)")
        if isinstance(url, str) and not url and p.get("Silent") is True:
            fail(where, "Silent true with an empty Url makes no sense (nothing to run)")
        # signers
        sg = p.get("Signers")
        if not isinstance(sg, list) or not sg or not all(isinstance(x, str) and x for x in sg):
            fail(where, "Signers must be a non-empty list")
        else:
            allowed = [s.lower() for s in signers_pol]
            if kind == "StoreApp":
                allowed += [s.lower() for s in ms_signers]
            for s in sg:
                if s.lower() not in allowed:
                    fail(where, "signer %r is not in policy.json Signers.%s - add it there" % (s, vendor))
        # silent
        if p.get("Silent") is True and itype in ("Exe", "Msi") and not (p.get("SilentArgs") or "").strip():
            fail(where, "Silent true on %s needs SilentArgs" % itype)
        # architectures
        ar = p.get("Architectures")
        if not isinstance(ar, list) or not ar or any(a not in ARCHS for a in ar):
            fail(where, "Architectures must be a non-empty list of %s" % sorted(ARCHS))
    if failures == before:
        ok(name, "%d packages, schema, domains and signers OK" % len(pkgs))
    return doc


def probe(url, timeout=12):
    import urllib.request
    import urllib.error
    hdr = {"User-Agent": "Mozilla/5.0 (PrinterInstaller catalog check)"}
    try:
        req = urllib.request.Request(url, method="HEAD", headers=hdr)
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, ""
    except urllib.error.HTTPError as e:
        if e.code not in (403, 405, 501):
            return e.code, ""
    except Exception as e:  # noqa
        return 0, str(e)
    try:
        h2 = dict(hdr)
        h2["Range"] = "bytes=0-0"
        req = urllib.request.Request(url, headers=h2)
        with urllib.request.urlopen(req, timeout=timeout) as r:
            r.read(1)
            return r.status, "(GET range)"
    except urllib.error.HTTPError as e:
        return e.code, "(GET range)"
    except Exception as e:  # noqa
        return 0, str(e)


def main():
    global failures
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("files", nargs="*", help="catalog files (default: every <vendor>.json next to this script)")
    ap.add_argument("--policy", default=str(ROOT / "policy.json"))
    ap.add_argument("--check-urls", action="store_true", help="HEAD/range-GET each Url and template (network)")
    a = ap.parse_args()
    try:
        policy = json.loads(Path(a.policy).read_bytes().decode("utf-8"))
    except Exception as e:  # noqa
        print("FAIL  policy.json: %s" % e)
        return 1
    files = [Path(f) for f in a.files] or [HERE / (v + ".json") for v in VENDORS]
    seen, docs = {}, []
    for f in files:
        if not f.exists():
            fail(f.name, "file not found")
            continue
        d = check_file(f, policy, seen)
        if d:
            docs.append((f.name, d))
    if a.check_urls:
        for name, d in docs:
            urls = []
            t = d.get("SupportUrlTemplate", "")
            if t:
                urls.append(("template", t.replace("{Model}", quote("MFC-L2750DW"))))
            for p in d.get("Packages", []):
                if p.get("Url"):
                    urls.append((p.get("Id"), p["Url"]))
                if p.get("SupportUrl"):
                    urls.append((p.get("Id") + " support", p["SupportUrl"].replace("{Model}", quote("MFC-L2750DW"))))
            done = set()
            for label, u in urls:
                if u in done:
                    continue
                done.add(u)
                code, extra = probe(u)
                line = "%s [%s]: HTTP %s %s %s" % (name, label, code, extra, u)
                if 200 <= code < 400:
                    print("PASS  URL " + line)
                else:
                    print("WARN  URL " + line)   # a dead or filtered URL is a warning, not a schema failure
    print("")
    if failures:
        print("RESULT: FAIL (%d problem%s)" % (failures, "" if failures == 1 else "s"))
        return 1
    print("RESULT: PASS (%d file%s, %d unique ids)" % (len(docs), "" if len(docs) == 1 else "s", len(seen)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
