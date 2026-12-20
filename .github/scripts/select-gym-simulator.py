import json
import re
import sys


def version(parts):
    return tuple(int(part or 0) for part in parts)


def select_device(devices, sdk):
    runtimes = []
    for identifier, entries in devices.items():
        match = re.fullmatch(
            r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-([0-9]+)-([0-9]+)(?:-([0-9]+))?",
            identifier,
        )
        if match and (runtime := version(match.groups())) <= sdk:
            runtimes.append((runtime, entries))
    phones = [
        device
        for _, entries in sorted(runtimes, key=lambda entry: entry[0], reverse=True)
        for device in entries
        if device["name"].startswith("iPhone")
    ]
    pro = [device for device in phones if "Pro" in device["name"] and "Max" not in device["name"]]
    return next(iter(pro or phones), None)


if __name__ == "__main__":
    sdk = re.fullmatch(r"([0-9]+)(?:\.([0-9]+))?(?:\.([0-9]+))?", sys.argv[1])
    if not sdk:
        sys.exit(f"Unrecognized iPhone Simulator SDK version: {sys.argv[1]}")
    device = select_device(json.load(sys.stdin)["devices"], version(sdk.groups()))
    if not device:
        sys.exit(f"No available iPhone simulator at or below SDK {sys.argv[1]}")
    print(device["udid"])
