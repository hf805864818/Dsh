#!/usr/bin/env python3
"""Expand Xcode build settings in Runner.entitlements for an ldid signature.

`flutter build ios --no-codesign` never runs the Xcode entitlement step, so the
file has to be handed to ldid directly. Xcode variables such as
`$(AppIdentifierPrefix)` are not expanded by ldid; leaving them literal would
write a keychain group that no process can own. The TrollStore keys are added
here because the installer dumps this blob and re-signs with it, and a missing
`application-identifier` makes that re-sign refuse the app.
"""

import plistlib
import sys

BUNDLE_ID = "io.github.ccch1mneyyy.dshgo"
TEAM = "TROLLTROLL"


def expand(value):
    if isinstance(value, str):
        return value.replace("$(AppIdentifierPrefix)", TEAM + ".").replace(
            "$(PRODUCT_BUNDLE_IDENTIFIER)", BUNDLE_ID
        )
    if isinstance(value, list):
        return [expand(item) for item in value]
    if isinstance(value, dict):
        return {key: expand(item) for key, item in value.items()}
    return value


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: expand-entitlements.py <source.plist> <output.plist>")
    with open(sys.argv[1], "rb") as source:
        entitlements = expand(plistlib.load(source))
    entitlements.setdefault("application-identifier", TEAM + ".*")
    entitlements.setdefault("com.apple.developer.team-identifier", TEAM)
    entitlements.setdefault("get-task-allow", True)
    groups = entitlements.setdefault("keychain-access-groups", [])
    for group in (TEAM + ".*", "com.apple.token"):
        if group not in groups:
            groups.append(group)
    with open(sys.argv[2], "wb") as output:
        plistlib.dump(entitlements, output)


if __name__ == "__main__":
    main()
