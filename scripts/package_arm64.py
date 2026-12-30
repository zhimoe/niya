#!/usr/bin/env python3
"""Build ARM64 Niya packages for UTM virtual-machine verification.

These packages are not part of the default x64 release build. Run this script
only when validating the ARM64 binaries inside a UTM VM.
"""

import argparse
from pathlib import Path
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
TARGETS = ("linux", "windows", "macos")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", nargs="?", choices=[*TARGETS, "all"], default="all")
    parser.add_argument("--openssl-lib-dir", type=Path, help="ARM64 OpenSSL 3 static libraries for macOS")
    parser.add_argument("--windows-openssl-lib-dir", type=Path,
                        help="ARM64 Windows OpenSSL 3 static libraries")
    args = parser.parse_args()

    targets = ("linux", "windows") if args.target == "all" else (args.target,)
    for target in targets:
        if target == "linux":
            command = [sys.executable, "scripts/package_unix.py", "linux", "--arch", "arm64"]
        elif target == "windows":
            if not args.windows_openssl_lib_dir:
                parser.error("Windows ARM64 packaging requires --windows-openssl-lib-dir")
            command = [
                sys.executable, "scripts/package_windows.py", "--arch", "arm64",
                "--openssl-lib-dir", str(args.windows_openssl_lib_dir),
            ]
        else:
            if not args.openssl_lib_dir:
                parser.error("macOS ARM64 packaging requires --openssl-lib-dir")
            command = [
                sys.executable, "scripts/package_unix.py", "macos", "--arch", "arm64",
                "--openssl-lib-dir", str(args.openssl_lib_dir),
            ]
        subprocess.run(command, cwd=ROOT, check=True)


if __name__ == "__main__":
    main()
