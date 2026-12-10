#!/usr/bin/env python3
"""Sign every bundled Mach-O leaf before sealing the helper and outer app."""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import subprocess
import sys

MAGIC = {
    b"\xfe\xed\xfa\xce",
    b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf",
    b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe",
    b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf",
    b"\xbf\xba\xfe\xca",
}


def sign_one(path: Path, identity: str, entitlements: str | None) -> Path:
    """単一の Mach-O バイナリを hardened runtime + タイムスタンプ付きで署名し、厳密検証する。"""
    command = [
        "/usr/bin/codesign",
        "--force",
        "--options",
        "runtime",
        "--timestamp",
        "--sign",
        identity,
    ]
    if entitlements is not None:
        command += ["--entitlements", entitlements]
    subprocess.run([*command, str(path)], check=True, timeout=120)
    subprocess.run(
        ["/usr/bin/codesign", "--verify", "--strict", str(path)], check=True, timeout=30
    )
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--identity", required=True)
    parser.add_argument("--entitlements", required=True)
    parser.add_argument(
        "--workers",
        type=int,
        default=int(os.environ.get("MOCHILOG_SIGN_WORKERS", "4")),
    )
    args = parser.parse_args()
    directory = args.directory.resolve()
    helper = directory / "mochilog-collector"
    if not helper.is_file():
        raise SystemExit("Compiled collector is missing.")
    binaries = []
    for path in sorted(directory.rglob("*")):
        if path.is_file() and not path.is_symlink():
            with path.open("rb") as stream:
                if stream.read(4) in MAGIC:
                    binaries.append(path)
    if helper not in binaries:
        raise SystemExit("Collector is not a Mach-O executable.")
    leaves = [path for path in binaries if path != helper]
    total = len(leaves) + 1
    workers = max(1, min(args.workers, 6))

    # 互いに独立した葉っぱバイナリ（.dylib / .so）を並列署名して TSA 待ち時間を短縮する
    if leaves:
        completed = 0
        with ThreadPoolExecutor(max_workers=workers) as pool:
            futures = {
                pool.submit(sign_one, path, args.identity, None): path for path in leaves
            }
            for future in as_completed(futures):
                signed = future.result()
                completed += 1
                print(
                    f"Signing collector {completed}/{total}: {signed.relative_to(directory)}",
                    flush=True,
                )

    # 全依存ライブラリ署名完了後にメイン実行ファイル本体を entitlements 付きで署名する
    sign_one(helper, args.identity, args.entitlements)
    print(f"Signing collector {total}/{total}: {helper.relative_to(directory)}", flush=True)


if __name__ == "__main__":
    main()
