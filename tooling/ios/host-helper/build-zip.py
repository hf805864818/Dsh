#!/usr/bin/env python3
"""Pack the manual-install zip (binary + scripts + README), deterministically."""
import os
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "dshgo-helper.zip")
FILES = [("hosthelper", "dshgo-hosthelper"), ("install.sh", "install.sh"), ("uninstall.sh", "uninstall.sh"), ("README.md", "README.md")]
MODES = {"dshgo-hosthelper": 0o755, "install.sh": 0o755, "uninstall.sh": 0o755, "README.md": 0o644}


def main():
    with zipfile.ZipFile(OUT, "w", zipfile.ZIP_DEFLATED) as archive:
        for source, name in FILES:
            path = os.path.join(HERE, source)
            if not os.path.isfile(path):
                raise SystemExit("missing " + path)
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            mode = MODES[name]
            info.external_attr = (0o100000 | mode) << 16
            with open(path, "rb") as handle:
                archive.writestr(info, handle.read())
    print(OUT)
    print("size", os.path.getsize(OUT))


if __name__ == "__main__":
    main()
