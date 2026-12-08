#!/usr/bin/env python3
"""Build a macOS or Linux Niya binary and a matching tar.gz archive."""

import argparse
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parents[1]
TARGET_CPUS = {"arm64": "arm64", "x64": "amd64"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=["macos", "linux"])
    parser.add_argument("--arch", choices=TARGET_CPUS, default="x64",
                        help="target architecture (default: x64; use arm64 only for UTM verification)")
    parser.add_argument("--openssl-lib-dir", type=Path, help="macOS OpenSSL 3 static libraries")
    parser.add_argument("--openssl-license", type=Path, help="license for the macOS OpenSSL build")
    args = parser.parse_args()

    nim = shutil.which("nim")
    if not nim:
        parser.error("Nim must be on PATH")
    env = os.environ.copy()
    if args.target == "macos":
        if not shutil.which("xcrun") or not args.openssl_lib_dir or not args.openssl_license:
            parser.error("macOS packaging requires Xcode and arm64/x64 OpenSSL libraries and license")
        libraries = [args.openssl_lib_dir.resolve() / name for name in ("libssl.a", "libcrypto.a")]
        if not all(path.is_file() for path in [*libraries, args.openssl_license]):
            parser.error("provide libssl.a, libcrypto.a and the OpenSSL license")
        env["MACOSX_DEPLOYMENT_TARGET"] = "11.0"
    else:
        zig = shutil.which("zig")
        if not zig:
            parser.error("Zig must be on PATH for the Linux target")

    output = ROOT / "dist" / args.target
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".niya-package-", dir=output) as work_dir:
        work = Path(work_dir)
        command = [nim, "c", "-d:release", "--cc:clang", f"--cpu:{TARGET_CPUS[args.arch]}",
                   f"--nimcache:{work / 'cache'}", f"-o:{work / 'niya'}"]
        if args.target == "macos":
            arch = "x86_64" if args.arch == "x64" else "arm64"
            command += ["--os:macosx", f"--passC:-arch {arch}", f"--passL:-arch {arch}",
                        "--dynlibOverride:ssl", "--dynlibOverride:crypto", "-d:sslVersion=3"]
            command += [f"--passL:{shlex.quote(str(path))}" for path in libraries]
            requirements = "Requires macOS 11 or later. OpenSSL 3 is linked into Niya."
            shutil.copyfile(args.openssl_license, work / "OpenSSL-LICENSE.txt")
        else:
            arch = "x86_64" if args.arch == "x64" else "aarch64"
            wrapper = work / "zig-cc"
            wrapper.write_text(
                f'#!/bin/sh\nexec {shlex.quote(zig)} cc -target {arch}-linux-gnu.2.28 "$@"\n',
                encoding="utf-8",
            )
            wrapper.chmod(0o700)
            command += ["--os:linux", f"--clang.exe:{wrapper}", f"--clang.linkerexe:{wrapper}"]
            requirements = "Requires glibc 2.28 or later, OpenSSL 3 and system CA certificates."
        subprocess.run([*command, "src/niya.nim"], cwd=ROOT, env=env, check=True)
        shutil.copyfile(ROOT / "LICENSE", work / "LICENSE")
        (work / "README.md").write_text(
            "# Niya\n\n"
            f"{requirements}\n\n"
            "Run `./niya --version` and `./niya --help`. Use `./niya auth login <provider>` to "
            "configure a provider. Niya uses the Pi configuration in `~/.pi/agent` by default.\n",
            encoding="utf-8",
        )
        members = ["niya", "LICENSE", "README.md"]
        if args.target == "macos":
            members.append("OpenSSL-LICENSE.txt")
        archive_name = f"niya-{args.target}-{args.arch}.tar.gz"
        with tarfile.open(work / archive_name, "w:gz") as archive:
            for name in sorted(members):
                archive.add(work / name, arcname=name)
        package_dir = output / args.arch
        package_dir.mkdir(exist_ok=True)
        for name in members:
            (work / name).replace(package_dir / name)
        (work / archive_name).replace(output / archive_name)
    print(f"{output / args.arch} and {output / archive_name}")


if __name__ == "__main__":
    main()
