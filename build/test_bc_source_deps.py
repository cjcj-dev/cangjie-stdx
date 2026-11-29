"""Run in a private, completed native Linux build with its SDK environment active:
    python3 build/test_bc_source_deps.py
"""
import os
from pathlib import Path
import subprocess


ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build_temp/build"
SOURCE = ROOT / "src/stdx/encoding/hex/hex_string.cj"


def rebuild():
    subprocess.run(["cmake", "--build", str(BUILD), "--target", "cangjieCJNATIVEHex_bc"],
                   check=True)


def mtimes(outputs):
    return tuple(path.stat().st_mtime_ns for path in outputs)


def main():
    # Warm the real target before taking timestamps (including after a reconfigure).
    rebuild()
    modules = BUILD / "modules"
    archive, = modules.glob("linux_*_cjnative/stdx/stdx.encoding.hex.a")
    bitcode = archive.parent.parent.with_name(archive.parent.parent.name + "_bc") / "stdx/libstdx.encoding.hex.bc"
    outputs = archive, bitcode
    before = mtimes(outputs)
    rebuild()
    if mtimes(outputs) != before:
        raise AssertionError("unchanged package was rebuilt before the source edit")

    original = SOURCE.stat()
    try:
        # Touch the existing file in place; adding/replacing it would also dirty its directory.
        os.utime(SOURCE, None)
        touched = SOURCE.stat().st_mtime_ns
        if touched <= max(before):
            raise RuntimeError("source timestamp did not advance beyond the built outputs")
        rebuild()
        after = mtimes(outputs)
        print(f"source={SOURCE} touched_ns={touched}")
        for path, old, new in zip(outputs, before, after):
            print(f"{path} mtime_ns: {old} -> {new}")
        if after[0] <= before[0]:
            raise AssertionError("ordinary archive did not rebuild after the source edit")
        if after[1] <= before[1]:
            raise AssertionError("LTO bitcode did not rebuild after the source edit")
    finally:
        os.utime(SOURCE, ns=(original.st_atime_ns, original.st_mtime_ns))


if __name__ == "__main__":
    main()
