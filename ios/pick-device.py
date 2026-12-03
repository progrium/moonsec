#!/usr/bin/env python3
"""Pick the device `make device` installs on, from `xcrun devicectl list devices --json-output`.

  pick-device.py DEVICES_JSON PLATFORM [PROFILE_PLIST] [WANTED]

PLATFORM is iOS or tvOS. PROFILE_PLIST is the decoded provisioning profile: when it lists
ProvisionedDevices, devices it doesn't list are skipped (they couldn't run the app).
WANTED (DEVICE=...) is a name, CoreDevice identifier or UDID; it is matched against every
device, of any platform or state. Without it the device must be paired, and one that is
connected now beats one that is only paired (devicectl also lists paired devices that are
off or out of reach, as "unavailable"). If two are equally good, nothing is guessed.

Prints the CoreDevice identifier on stdout; everything else goes to stderr.
"""
import json
import plistlib
import sys


def main():
    path, platform = sys.argv[1], sys.argv[2]
    profile = sys.argv[3] if len(sys.argv) > 3 else ""
    wanted = sys.argv[4] if len(sys.argv) > 4 else ""
    with open(path) as f:
        devices = json.load(f)["result"]["devices"]

    def info(d):
        hw = d.get("hardwareProperties", {})
        cp = d.get("connectionProperties", {})
        return {
            "id": d.get("identifier", ""),
            "name": d.get("deviceProperties", {}).get("name", "?"),
            "udid": hw.get("udid", ""),
            "platform": hw.get("platform", ""),
            "model": hw.get("marketingName", hw.get("productType", "")),
            "pairing": cp.get("pairingState", ""),
            "tunnel": cp.get("tunnelState", ""),
        }

    ds = [info(d) for d in devices]

    def line(d):
        return "  %s  %s  udid %s  (%s, %s)" % (
            d["id"], d["name"], d["udid"] or "?", d["pairing"] or "?", d["tunnel"] or "?")

    if wanted:
        w = wanted.lower()
        hits = [d for d in ds if w in (d["id"].lower(), d["udid"].lower(), d["name"].lower())]
        if len(hits) != 1:
            print("DEVICE=%s matches %d devices:" % (wanted, len(hits)), file=sys.stderr)
            for d in (hits or ds):
                print(line(d), file=sys.stderr)
            return 1
        print(hits[0]["id"])
        return 0

    ds = [d for d in ds if d["platform"] == platform]
    if not ds:
        print("no %s device; pair one first (see README.md)" % platform, file=sys.stderr)
        return 1

    provisioned = None
    if profile:
        try:
            with open(profile, "rb") as f:
                provisioned = plistlib.load(f).get("ProvisionedDevices")
        except (OSError, plistlib.InvalidFileException):
            provisioned = None
    if provisioned:
        p = {u.lower() for u in provisioned}
        inprof = [d for d in ds if not d["udid"] or d["udid"].lower() in p]
        for d in ds:
            if d not in inprof:
                print("skipping %s (%s): not in the profile" % (d["name"], d["udid"] or "?"),
                      file=sys.stderr)
        ds = inprof

    paired = [d for d in ds if d["pairing"] == "paired"]
    connected = [d for d in paired if d["tunnel"] == "connected"]
    reachable = [d for d in paired if d["tunnel"] != "unavailable"]
    for group in (connected, reachable):
        if len(group) == 1:
            print(group[0]["id"])
            return 0
        if len(group) > 1:
            print("more than one %s device could be the one; set DEVICE to one of:" % platform,
                  file=sys.stderr)
            for d in group:
                print(line(d), file=sys.stderr)
            return 1
    print("no paired %s device is reachable now (turn it on, same network as the Mac);" % platform,
          file=sys.stderr)
    for d in ds:
        print(line(d), file=sys.stderr)
    print("or set DEVICE to one of them", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
