#!/usr/bin/env python3
"""Check that every localization key referenced from Swift sources exists in the
string catalog. Heuristic but catches typos and forgotten translations, which
the plain "has en+vi" check cannot.

Only strings that look like keys (contain a dot, no whitespace) are checked, and
SF Symbol names are excluded because they are passed to systemImage:.
"""
import glob
import json
import re
import sys

KEY_PATTERNS = [
    r'Text\("([^"]+)"\)',
    r'Button\("([^"]+)"',
    r'Label\("([^"]+)",\s*systemImage',
    r'Section\("([^"]+)"',
    r'navigationTitle\("([^"]+)"',
    r'\.alert\("([^"]+)"',
    r'confirmationDialog\("([^"]+)"',
    r'String\(localized:\s*"([^"]+)"',
    r'LocalizedStringKey\("([^"]+)"',
    r'TextField\("([^"]+)"',
    r'Toggle\("([^"]+)"',
]

catalog_keys = set()
for path in glob.glob("**/Localizable.xcstrings", recursive=True):
    with open(path, encoding="utf-8") as handle:
        catalog_keys.update(json.load(handle).get("strings", {}).keys())

missing = []
for path in glob.glob("App/**/*.swift", recursive=True) + glob.glob("Shared/**/*.swift", recursive=True):
    with open(path, encoding="utf-8") as handle:
        for line_number, line in enumerate(handle, start=1):
            if "systemImage" in line or "systemName" in line:
                continue
            for pattern in KEY_PATTERNS:
                for match in re.finditer(pattern, line):
                    key = match.group(1)
                    if "." not in key or " " in key or key.startswith("http"):
                        continue
                    if "\\(" in key:
                        continue
                    if key not in catalog_keys:
                        missing.append(f"{path}:{line_number}: missing key '{key}'")

if missing:
    print("\n".join(missing), file=sys.stderr)
    print(f"{len(missing)} localization key(s) missing from the catalog", file=sys.stderr)
    sys.exit(1)

print(f"localization keys ok ({len(catalog_keys)} catalog keys)")
