#!/usr/bin/env python3
"""Print the UDID of the best available iPhone simulator.

Prefers the newest installed iOS runtime that has an available iPhone device.
"""
import json
import re
import subprocess
import sys


def runtime_version(runtime_id: str) -> tuple:
    match = re.search(r"iOS-(\d+)(?:-(\d+))?", runtime_id)
    if not match:
        return (0, 0)
    return (int(match.group(1)), int(match.group(2) or 0))


def main() -> int:
    raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"])
    data = json.loads(raw)
    candidates = []
    for runtime_id, devices in data.get("devices", {}).items():
        if "iOS" not in runtime_id:
            continue
        version = runtime_version(runtime_id)
        for device in devices:
            if "iphone" in device.get("name", "").lower():
                candidates.append((version, device["name"], device["udid"]))
    if not candidates:
        print("no available iPhone simulator found", file=sys.stderr)
        return 1
    candidates.sort(reverse=True)
    print(candidates[0][2])
    return 0


if __name__ == "__main__":
    sys.exit(main())
