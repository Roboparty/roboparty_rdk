#!/usr/bin/env python3
"""Copy minimal vendor compat libs from the noble sysroot, then write SHA256SUMS."""

import argparse
import hashlib
import os
import shutil
import subprocess
import sys

EXTRA_SEEDS = [
    "libminizip.so.1",
    "libkcapi.so.1",
]

# Provided by the target OS; never shadow glibc/libstdc++/libgcc/OpenSSL 3/zlib.
SKIP = {
    "libc.so.6", "libm.so.6", "libpthread.so.0", "libdl.so.2", "librt.so.1",
    "libgcc_s.so.1", "libstdc++.so.6", "ld-linux-aarch64.so.1",
    "libssl.so.3", "libcrypto.so.3", "libz.so.1",
}

SEARCH = [
    "usr/lib/aarch64-linux-gnu",
    "lib/aarch64-linux-gnu",
    "usr/lib",
    "lib",
    "usr/hobot/lib",
]


def build_index(root):
    index = {}
    for rel in SEARCH:
        directory = os.path.join(root, rel)
        if not os.path.isdir(directory):
            continue
        for name in os.listdir(directory):
            index.setdefault(name, os.path.join(directory, name))
    return index


def needed(path):
    try:
        out = subprocess.check_output(
            ["readelf", "-d", path], text=True, stderr=subprocess.DEVNULL)
    except Exception:
        return []
    deps = []
    for line in out.splitlines():
        if "NEEDED" in line and "[" in line:
            deps.append(line.split("[", 1)[1].split("]", 1)[0])
    return deps


def collect(root, outdir):
    index = build_index(root)
    queue = list(EXTRA_SEEDS)
    seen = set()
    copied = {}

    while queue:
        soname = queue.pop(0)
        if soname in seen or soname in SKIP:
            continue
        seen.add(soname)
        src = index.get(soname)
        if not src:
            print(f"missing in source: {soname}", file=sys.stderr)
            continue
        real = os.path.realpath(src)
        realname = os.path.basename(real)
        if realname not in copied:
            copied[realname] = real
        if soname != realname:
            copied[soname] = (real, realname)
        for dep in needed(real):
            if dep not in seen and dep not in SKIP:
                queue.append(dep)

    os.makedirs(outdir, exist_ok=True)
    for name, value in copied.items():
        dst = os.path.join(outdir, name)
        if os.path.islink(dst) or os.path.exists(dst):
            os.remove(dst)
        if isinstance(value, tuple):
            target = os.path.basename(value[0])
            os.symlink(target, dst)
        else:
            shutil.copy2(value, dst)

    prebuilt = os.path.join(os.path.dirname(os.path.abspath(__file__)), "prebuilt")
    if os.path.isdir(prebuilt):
        for name in os.listdir(prebuilt):
            src = os.path.join(prebuilt, name)
            dst = os.path.join(outdir, name)
            if os.path.islink(dst) or os.path.exists(dst):
                os.remove(dst)
            if os.path.islink(src):
                os.symlink(os.readlink(src), dst)
            else:
                shutil.copy2(src, dst)

    sums = os.path.join(outdir, "SHA256SUMS")
    with open(sums, "w") as handle:
        for name in sorted(os.listdir(outdir)):
            path = os.path.join(outdir, name)
            if name == "SHA256SUMS" or os.path.islink(path):
                continue
            digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
            handle.write(f"{digest}  {name}\n")
    return copied


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("sysroot")
    parser.add_argument("outdir")
    args = parser.parse_args()
    copied = collect(args.sysroot, args.outdir)
    total = sum(os.path.getsize(os.path.join(args.outdir, n))
                for n in os.listdir(args.outdir)
                if not os.path.islink(os.path.join(args.outdir, n)))
    print(f"copied {len(copied)} entries, {total / 1024 / 1024:.1f} MiB")
    print(f"SHA256SUMS: {os.path.join(args.outdir, 'SHA256SUMS')}")


if __name__ == "__main__":
    main()
