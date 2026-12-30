#!/usr/bin/env python3
"""Cross-compile a single-file Niya executable for Windows from macOS or Linux.

OpenSSL 3 is statically linked and the CA certificate bundle is embedded. The
only runtime external file needed for shell tools is Git for Windows (Bash).
"""

import argparse
from pathlib import Path
import shlex
import shutil
import struct
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
TARGETS = {
    "x64": {
        "cpu": "amd64",
        "zig_target": "x86_64-windows-gnu",
        "machine": 0x8664,
    },
    "arm64": {
        "cpu": "arm64",
        "zig_target": "aarch64-windows-gnu",
        "machine": 0xAA64,
    },
}


def verify_machine(path, expected):
    with path.open("rb") as stream:
        if stream.read(2) != b"MZ":
            raise ValueError(f"Missing Windows executable signature in {path.name}")
        stream.seek(0x3C)
        pe_offset = struct.unpack("<I", stream.read(4))[0]
        stream.seek(pe_offset)
        signature, machine = struct.unpack("<4sH", stream.read(6))
    if signature != b"PE\0\0" or machine != expected:
        raise ValueError(f"Unexpected Windows binary architecture in {path.name}")


def imported_dlls(path):
    data = path.read_bytes()
    pe_offset = struct.unpack_from("<I", data, 0x3C)[0]
    section_count = struct.unpack_from("<H", data, pe_offset + 6)[0]
    optional_size = struct.unpack_from("<H", data, pe_offset + 20)[0]
    optional = pe_offset + 24
    magic = struct.unpack_from("<H", data, optional)[0]
    dirs_offset = optional + (112 if magic == 0x20B else 96)
    import_rva, _ = struct.unpack_from("<II", data, dirs_offset + 8)
    sections = []
    for index in range(section_count):
        entry = pe_offset + 24 + optional_size + index * 40
        virtual_size, virtual_addr, raw_size, raw_ptr = struct.unpack_from("<IIII", data, entry + 8)
        sections.append((virtual_addr, max(virtual_size, raw_size), raw_ptr))

    def rva_to_offset(rva):
        for virtual_addr, size, raw_ptr in sections:
            if virtual_addr <= rva < virtual_addr + size:
                return raw_ptr + (rva - virtual_addr)
        raise ValueError(f"Unmapped RVA {rva:#x} in {path.name}")

    names = []
    offset = rva_to_offset(import_rva)
    while True:
        _, _, _, name_rva, _ = struct.unpack_from("<IIIII", data, offset)
        if name_rva == 0:
            break
        name_offset = rva_to_offset(name_rva)
        end = data.index(b"\0", name_offset)
        names.append(data[name_offset:end].decode("ascii", errors="replace"))
        offset += 20
    return names


def package_target(arch, nim, zig, openssl_lib_dir, work, output):
    target = TARGETS[arch]
    libraries = [openssl_lib_dir / name for name in ("libssl.a", "libcrypto.a")]
    if not all(path.is_file() for path in libraries):
        raise ValueError(f"Missing OpenSSL static libraries in {openssl_lib_dir}")

    exe = work / f"niya-windows-{arch}.exe"
    wrapper = work / f"zig-{arch}"
    wrapper.write_text(f'#!/bin/sh\nexec {shlex.quote(zig)} cc -target {target["zig_target"]} "$@"\n')
    wrapper.chmod(0o700)
    command = [
        nim, "c", "-d:release", "--os:windows", f'--cpu:{target["cpu"]}', "--cc:clang",
        f"--clang.exe:{wrapper}", f"--clang.linkerexe:{wrapper}", f"--nimcache:{work / ('cache-' + arch)}",
        # Nim canonicalizes dynlib names by stripping "lib" and truncating at
        # '.', so "libssl-3.dll" needs "ssl-3" (not just "ssl") to be
        # overridden; otherwise the binary still loads the DLL at runtime.
        "--dynlibOverride:ssl", "--dynlibOverride:crypto",
        "--dynlibOverride:ssl-3", "--dynlibOverride:crypto-3", "-d:sslVersion=3",
        *(f"--passL:{shlex.quote(str(path))}" for path in libraries),
        "--passL:-lws2_32", "--passL:-lgdi32", "--passL:-lcrypt32",
        f"-o:{exe}", "src/niya.nim",
    ]
    subprocess.run(command, cwd=ROOT, check=True)

    verify_machine(exe, target["machine"])
    dlls = imported_dlls(exe)
    dynamic_ssl = [name for name in dlls if "libssl" in name.lower() or "libcrypto" in name.lower()]
    if dynamic_ssl:
        raise ValueError(f"niya.exe still imports dynamic OpenSSL libraries: {', '.join(dynamic_ssl)}")
    exe_bytes = exe.read_bytes()
    runtime_ssl = [name for name in ("libssl-", "libcrypto-") if name.encode() in exe_bytes]
    if runtime_ssl:
        raise ValueError(f"niya.exe still references runtime OpenSSL libraries: {', '.join(runtime_ssl)}")
    if b"-----BEGIN CERTIFICATE-----" not in exe_bytes:
        raise ValueError("niya.exe does not contain the embedded CA bundle")

    target_path = output / exe.name
    exe.replace(target_path)
    print(f"{arch}: {target_path}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=list(TARGETS), default="x64",
                        help="target architecture (default: x64; use arm64 only for UTM verification)")
    parser.add_argument("--openssl-lib-dir", type=Path, required=True,
                        help="directory containing OpenSSL 3 static libssl.a and libcrypto.a")
    args = parser.parse_args()
    nim, zig = shutil.which("nim"), shutil.which("zig")
    if not nim or not zig:
        parser.error("Nim and Zig must be on PATH")

    output = ROOT / "dist" / "windows"
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".niya-package-", dir=output) as tmp:
        package_target(args.arch, nim, zig, args.openssl_lib_dir.resolve(),
                       Path(tmp), output)


if __name__ == "__main__":
    main()
