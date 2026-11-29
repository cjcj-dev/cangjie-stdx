"""Run the public Linux macro regression: source envsetup.sh, then run.py INSTALL_PREFIX."""
import hashlib
import os
import re
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile

fixtures = Path(__file__).resolve().parent


def run(argv, cwd, env, *, rejection=None, check=True):
    print("+", shlex.join(map(str, argv)), flush=True)
    result = subprocess.run(argv, cwd=cwd, env=env, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=90)
    print(result.stdout, end="")
    print(f"rc={result.returncode}", flush=True)
    if rejection is not None:
        if result.returncode == 0 or rejection not in result.stdout:
            raise RuntimeError(f"expected rejection: {rejection}")
    elif check:
        result.check_returncode()
    return result


def identity(path):
    print(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path}")


def binary_identity(binary, cwd, env):
    identity(binary)
    loaded = run(["ldd", binary], cwd, env).stdout
    for name in ("libstdx.contract.runtime.so", "libcangjie-runtime.so", "libboundscheck.so"):
        path = re.search(rf"^\s*{re.escape(name)} => (/.*?) \(0x", loaded, re.MULTILINE)
        if path is None:
            raise RuntimeError(f"ldd did not resolve {name} for {binary}")
        identity(Path(path[1]))


def suite(dyn, root, modes):
    sdk = Path(os.environ["CANGJIE_HOME"])
    cjc = sdk / "bin/cjc"
    for path in (cjc, dyn / "lib-macro_stdx.contract.macros.so", dyn / "libstdx.contract.macros.generate.bc"):
        identity(path)
    lib = root / "lib"
    writer = root / "parent-meta"
    copies = [root / "installed-meta", root / "duplicate-meta"]
    for path in (lib, writer):
        path.mkdir()
    env = dict(os.environ, LD_LIBRARY_PATH=f"{dyn}:{lib}:" + os.environ.get("LD_LIBRARY_PATH", ""))
    def package(name, *dirs):
        return dict(env, CANGJIE_STDX_CONTRACT_PKG_NAME=name,
                    CANGJIE_STDX_CONTRACT_META_DIR=os.pathsep.join(map(str, dirs)))
    args = ["--import-path", dyn, "-L", dyn, "-lstdx.contract.runtime"]
    run([cjc, fixtures / "parent.cj", *args, "--output-type=dylib", "-o", lib / "libmeterapi.so"],
        lib, package("meterapi", writer))
    record = writer / "meterapi.Meter.cmeta"
    if not record.stat().st_size:
        raise RuntimeError("empty parent metadata")
    identity(record)
    for copy in copies:
        shutil.copytree(writer, copy)
    shutil.rmtree(writer)
    consume = [cjc, fixtures / "consumer.cj", *args, "--import-path", lib, "-L", lib, "-lmeterapi",
               "-o", root / "consumer"]
    run(consume, root, package("consumer", root / "missing"),
        rejection="parent contract metadata is unavailable")
    run([cjc, fixtures / "shadow.cj", *args], root, package("shadow", root / "shadow-meta"),
        rejection="contract variable `cached` is shadowed by a local declaration")
    run([cjc, fixtures / "reserved.cj", *args], root, env,
        rejection="`_contract_do_while_first_iteration` is reserved for generated code")
    run(consume, root, package("consumer", root / "child-meta", *copies))
    binary = root / "consumer"
    binary_identity(binary, root, env)
    failed = []
    for mode in modes:
        for case in ("continue", "break", "primary", "property", "shadow", "inherit"):
            proc = run([binary, mode, case], root, env, check=False)
            if proc.returncode or f"ASSERT {mode} {case} = true" not in proc.stdout.splitlines():
                failed.append((mode, case))
    # Compile separately: failure to expand nested loops must not hide sibling cases.
    nested = root / "nested"
    compiled = run([cjc, fixtures / "nested.cj", *args, "-o", nested], root, env, check=False)
    print(f"ASSERT compile {root.name}/nested = {compiled.returncode == 0}")
    if compiled.returncode:
        failed.append((root.name, "compile nested"))
    else:
        binary_identity(nested, root, env)
        for mode in modes:
            proc = run([nested, mode], root, env, check=False)
            if proc.returncode or f"ASSERT {mode} nested = true" not in proc.stdout.splitlines():
                failed.append((mode, "nested"))
    # Keep the reviewer's source unchanged. A second source file configures and
    # reports the process switch before main, including for the demoted run.
    public = root / "public"
    compiled = run([cjc, fixtures / "public.cj", fixtures / "public_mode.cj", *args, "-o", public],
                   root, env, check=False)
    if compiled.returncode:
        failed.append((root.name, "compile public"))
    else:
        binary_identity(public, root, env)
        for mode in modes:
            proc = run([public], root, dict(env, CONTRACT_TEST_MODE=mode), check=False)
            before = "false" if mode == "off" else "true"
            enabled = "true" if mode == "on" else "false"
            expected = [f"mode={mode} before={before} enabled={enabled}", "body", "condition"]
            if proc.returncode or proc.stdout.splitlines() != expected:
                failed.append((mode, "public"))
    return failed


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="installed-contract-") as tmp:
        root = Path(tmp)
        installed = Path(sys.argv[1]).resolve() / "linux_x86_64_cjnative/dynamic/stdx"
        on = root / "on"
        on.mkdir()
        # A runtime demotion and an artifact compiled with contract_check=off are
        # distinct switches. The latter needs a rebuilt runtime, not a consumer flag.
        off = root / "off"
        off.mkdir()
        runtime = fixtures.parents[2] / "src/stdx/contract/runtime"
        for file in installed.glob("*contract*"):
            if file.name not in ("libstdx.contract.runtime.so", "stdx.contract.runtime.cjo"):
                (off / file.name).symlink_to(file)
        run([Path(os.environ["CANGJIE_HOME"]) / "bin/cjc", "-p", runtime, "--cfg", "contract_check=off",
             "--output-type=dylib", "-o", off / "libstdx.contract.runtime.so"], off, os.environ)
        failed = []
        for directory, libs, modes in [(on, installed, ("on", "demoted")), (off, off, ("off",))]:
            failed.extend(suite(libs, directory, modes))
        if failed:
            raise SystemExit(f"failed contract cases: {failed}")
