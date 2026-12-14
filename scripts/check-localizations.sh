#!/usr/bin/env python3
"""Fail if any Localizable.xcstrings key is missing a non-empty en/vi value."""
import glob
import json
import sys

failures = []
checked = 0

for path in glob.glob("**/Localizable.xcstrings", recursive=True):
    with open(path, encoding="utf-8") as handle:
        catalog = json.load(handle)
    for key, entry in catalog.get("strings", {}).items():
        checked += 1
        localizations = entry.get("localizations", {})
        for language in ("en", "vi"):
            unit = localizations.get(language, {}).get("stringUnit", {})
            if not unit.get("value", "").strip():
                failures.append(f"{path}: '{key}' has no {language} value")

if failures:
    print("\n".join(failures), file=sys.stderr)
    print(f"{len(failures)} localization problem(s)", file=sys.stderr)
    sys.exit(1)

print(f"localizations ok ({checked} keys)")
